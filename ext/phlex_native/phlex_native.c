// Native attribute serialisation and text escaping for Phlex.
//
// Attribute serialisation mirrors lib/phlex/sgml/attributes.rb and
// must produce byte-identical output. Anything outside the common path (Set,
// Date, Time, SafeObject, :style, subclasses, objects with singleton classes,
// non-ASCII top-level names, broken encodings, or anything the Ruby version
// would raise on) makes the whole call fall back to the Ruby implementation.

#include <ruby.h>
#include <ruby/encoding.h>
#include <ruby/ractor.h>
#include <ruby/atomic.h>
#include <limits.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

#if defined(__SSE2__)
#include <emmintrin.h>
#define PHLEX_SSE2 1
#elif defined(__ARM_NEON) && defined(__aarch64__)
#include <arm_neon.h>
#define PHLEX_NEON 1
#endif

#define MAX_DEPTH 32
#define PREFIX_CAPACITY 1024
#define NORMALIZED_CAPACITY 16

static ID id_Escape, id_html_escape, id_append;
static ID id_to_s, id_escape_value, id_unsafe_reference_p, id_unsafe_reference_list_p, id_compare_by_identity_p, id_Phlex, id_SGML, id_Attributes, id_SafeObject, id_SafeValue;
static VALUE sym_style, sym_id, sym_underscore;
static VALUE empty_string;
static int utf8_index, usascii_index;

// Set once by native_prepended, before any of them are read.
static VALUE attributes_module = Qnil, safe_object_module = Qnil, safe_value_class = Qnil;

typedef struct {
	VALUE receiver;
	VALUE string;
	char *ptr;
	long length;
	long capacity;
	int depth;
	// Whether everything written so far was 7-bit, so the result's coderange is known.
	int ascii_only;
	// Whether it's written straight after what the caller's String already
	// holds, up to `start`, rather than to a String nothing else can see.
	int shared;
	long start;
	char prefix[PREFIX_CAPACITY];
} output_t;

typedef struct {
	output_t *output;
	long prefix_length;
	int fallback;
	// What nested_name_needs_ruby_p would find in the prefix, so it can rule most names out without a scan.
	int prefix_needs_ruby;
	long prefix_normalized_length;
} nested_t;

// The string is hidden from ObjectSpace until it's finished, so nothing can
// change it behind the cached pointer while unsafe_reference? runs.
static void output_init(output_t *o, VALUE receiver, long capacity) {
	o->receiver = receiver;
	o->string = rb_str_buf_new(capacity);
	rb_obj_hide(o->string);
	// A new String is binary, and UTF-8's index always fits in its flags.
	ENCODING_SET_INLINED(o->string, utf8_index);
	o->ptr = RSTRING_PTR(o->string);
	o->length = 0;
	o->capacity = (long)rb_str_capacity(o->string);
	o->depth = 0;
	o->ascii_only = 1;
	o->shared = 0;
}

// Appending the result reads its coderange, which would mean scanning it again unless it's set here.
static VALUE output_finish(output_t *o) {
	rb_str_set_len(o->string, o->length);
	if (o->ascii_only) ENC_CODERANGE_SET(o->string, ENC_CODERANGE_7BIT);
	else ENC_CODERANGE_CLEAR(o->string);
	return rb_obj_reveal(o->string, rb_cString);
}

// Ruby raises the same error when a string would outgrow a long, which is 32 bits on Windows.
#define RAISE_TOO_BIG() rb_raise(rb_eArgError, "string size too big")

static void reserve(output_t *o, long n) {
	if (n > LONG_MAX - o->length) RAISE_TOO_BIG();
	if (o->length + n <= o->capacity) return;
	rb_str_set_len(o->string, o->length);
	rb_str_modify_expand(o->string, (o->length > n && o->length <= LONG_MAX / 2) ? o->length : n);
	o->ptr = RSTRING_PTR(o->string);
	o->capacity = (long)rb_str_capacity(o->string);

	if (o->shared) {
		// Anything that raises from here must leave the String as it was.
		char first = o->ptr[o->start];
		rb_str_set_len(o->string, o->start);
		o->ptr[o->start] = first;
	}
}

// memcpy, without a call for the short names and values attributes mostly have.
static inline void copy(char *out, const char *p, long n) {
	if (n > 16) {
		memcpy(out, p, n);
	} else if (n >= 8) {
		uint64_t head, tail;
		memcpy(&head, p, 8);
		memcpy(&tail, p + n - 8, 8);
		memcpy(out, &head, 8);
		memcpy(out + n - 8, &tail, 8);
	} else if (n >= 4) {
		uint32_t head, tail;
		memcpy(&head, p, 4);
		memcpy(&tail, p + n - 4, 4);
		memcpy(out, &head, 4);
		memcpy(out + n - 4, &tail, 4);
	} else {
		for (long i = 0; i < n; i++) out[i] = p[i];
	}
}

static inline void put(output_t *o, const char *p, long n) {
	reserve(o, n);
	copy(o->ptr + o->length, p, n);
	o->length += n;
}

// ` name`, with `="` after it when it has a value.
static inline void put_name(output_t *o, const char *name, long n, int value) {
	if (n > LONG_MAX - 3) RAISE_TOO_BIG();
	reserve(o, n + 3);
	char *out = o->ptr + o->length;
	*out++ = ' ';
	copy(out, name, n);
	out += n;
	if (value) {
		*out++ = '=';
		*out++ = '"';
	}
	o->length = out - o->ptr;
}

#define PUT_LITERAL(o, literal) put(o, literal, sizeof(literal) - 1)

static inline void put_char(output_t *o, char c) {
	reserve(o, 1);
	o->ptr[o->length++] = c;
}

// `<` and `>` differ only in bit 1, so `(c | 2) == '>'` matches both.
#define ANGLE_P(c) (((c) | 2) == '>')

// Has a zero byte, from Bit Twiddling Hacks. Only whether, not where.
#define SWAR_HAS_ZERO(x, ones) (((x) - (ones)) & ~(x) & ((ones) << 7))

static inline uint64_t swar_special_64(const char *p, uint64_t underscores) {
	const uint64_t ones = 0x0101010101010101ULL;
	uint64_t word;
	memcpy(&word, p, 8);
	return SWAR_HAS_ZERO(word ^ (ones * '"'), ones) | SWAR_HAS_ZERO((word | (ones * 2)) ^ (ones * '>'), ones) | SWAR_HAS_ZERO(word ^ underscores, ones);
}

static inline uint32_t swar_special_32(const char *p, uint32_t underscores) {
	const uint32_t ones = 0x01010101U;
	uint32_t word;
	memcpy(&word, p, 4);
	return SWAR_HAS_ZERO(word ^ (ones * '"'), ones) | SWAR_HAS_ZERO((word | (ones * 2)) ^ (ones * '>'), ones) | SWAR_HAS_ZERO(word ^ underscores, ones);
}

#if defined(PHLEX_NEON)
// Four bits per byte, so the first set bit's index over four is the first matching byte's.
static inline uint64_t neon_mask(uint8x16_t chunk, uint8x16_t quotes, uint8x16_t twos, uint8x16_t angles, uint8x16_t underscores) {
	uint8x16_t hits = vorrq_u8(vorrq_u8(vceqq_u8(chunk, quotes), vceqq_u8(chunk, underscores)), vceqq_u8(vorrq_u8(chunk, twos), angles));
	return vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(hits), 4)), 0);
}
#endif

// The index of the first byte put_value changes, or `n`: `"`, `<`, `>`, and `_` when dasherizing.
// Short inputs are read as two overlapping words, so there's never a byte-by-byte tail.
static inline long special_index(const char *p, long n, int dasherize) {
	// Without dasherizing, `_` is matched as a second `"`.
	unsigned char underscore = dasherize ? '_' : '"';
	long i = 0;

	if (n >= 16) {
#if defined(PHLEX_SSE2)
		const __m128i quotes = _mm_set1_epi8('"'), twos = _mm_set1_epi8(2), angles = _mm_set1_epi8('>'), underscores = _mm_set1_epi8((char)underscore);
#define SPECIAL_MASK(at) _mm_movemask_epi8(_mm_or_si128( \
			_mm_or_si128(_mm_cmpeq_epi8(_mm_loadu_si128((const __m128i *)(at)), quotes), _mm_cmpeq_epi8(_mm_loadu_si128((const __m128i *)(at)), underscores)), \
			_mm_cmpeq_epi8(_mm_or_si128(_mm_loadu_si128((const __m128i *)(at)), twos), angles)))
		for (; n - i >= 16; i += 16) {
			unsigned mask = (unsigned)SPECIAL_MASK(p + i);
			if (mask) return i + __builtin_ctz(mask);
		}
		if (i == n) return n;
		// The last 16 bytes overlap ones already checked, which had nothing to find.
		unsigned mask = (unsigned)SPECIAL_MASK(p + n - 16);
#undef SPECIAL_MASK
		return mask ? n - 16 + __builtin_ctz(mask) : n;
#elif defined(PHLEX_NEON)
		const uint8x16_t quotes = vdupq_n_u8('"'), twos = vdupq_n_u8(2), angles = vdupq_n_u8('>'), underscores = vdupq_n_u8(underscore);
#define SPECIAL_MASK(at) neon_mask(vld1q_u8((const uint8_t *)(at)), quotes, twos, angles, underscores)
		for (; n - i >= 16; i += 16) {
			uint64_t mask = SPECIAL_MASK(p + i);
			if (mask) return i + (__builtin_ctzll(mask) >> 2);
		}
		if (i == n) return n;
		uint64_t mask = SPECIAL_MASK(p + n - 16);
#undef SPECIAL_MASK
		return mask ? n - 16 + (__builtin_ctzll(mask) >> 2) : n;
#else
		uint64_t underscores = 0x0101010101010101ULL * underscore;
		for (; n - i >= 8; i += 8) {
			if (swar_special_64(p + i, underscores)) break;
		}
		if (n - i < 8) {
			if (i == n || !swar_special_64(p + n - 8, underscores)) return n;
			i = n - 8;
		}
#endif
	} else if (n >= 8) {
		uint64_t underscores = 0x0101010101010101ULL * underscore;
		if (!(swar_special_64(p, underscores) | swar_special_64(p + n - 8, underscores))) return n;
	} else if (n >= 4) {
		uint32_t underscores = 0x01010101U * underscore;
		if (!(swar_special_32(p, underscores) | swar_special_32(p + n - 4, underscores))) return n;
	}

	for (; i < n; i++) {
		unsigned char c = (unsigned char)p[i];
		if (c == '"' || ANGLE_P(c) || c == underscore) return i;
	}
	return n;
}

// The bytes escaping adds: five for each `"` and three for each `<` or `>`.
static long escaped_growth(const char *p, long n) {
	long quotes = 0, angles = 0, i = 0;

#if defined(PHLEX_SSE2)
	const __m128i quote = _mm_set1_epi8('"'), twos = _mm_set1_epi8(2), angle = _mm_set1_epi8('>');
	for (; n - i >= 16; i += 16) {
		__m128i chunk = _mm_loadu_si128((const __m128i *)(p + i));
		quotes += __builtin_popcount((unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(chunk, quote)));
		angles += __builtin_popcount((unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(_mm_or_si128(chunk, twos), angle)));
	}
#endif

	for (; i < n; i++) {
		unsigned char c = (unsigned char)p[i];
		quotes += c == '"';
		angles += ANGLE_P(c);
	}

	if (quotes > LONG_MAX / 5 || angles > (LONG_MAX - quotes * 5) / 3) RAISE_TOO_BIG();
	return quotes * 5 + angles * 3;
}

// Appends with `"`, `<` and `>` replaced by `&quot;`, `&lt;` and `&gt;`, and
// `_` by `-` when dasherizing, as UNSAFE_VALUE_CHARS and VALUE_ESCAPES do.
// Space is reserved before reading, so nothing can allocate mid-copy.
static void put_value(output_t *o, const char *p, long n, int dasherize) {
	long i = special_index(p, n, dasherize);

	if (i == n) {
		put(o, p, n);
		return;
	}

	long growth = escaped_growth(p + i, n - i);
	if (growth > LONG_MAX - n) RAISE_TOO_BIG();
	reserve(o, n + growth);
	char *out = o->ptr + o->length;
	copy(out, p, i);
	out += i;

	while (i < n) {
		switch (p[i]) {
			case '"': memcpy(out, "&quot;", 6); out += 6; break;
			case '<': memcpy(out, "&lt;", 4); out += 4; break;
			case '>': memcpy(out, "&gt;", 4); out += 4; break;
			default: *out++ = '-';
		}
		i++;
		long run = special_index(p + i, n - i, dasherize);
		copy(out, p + i, run);
		out += run;
		i += run;
	}

	o->length = out - o->ptr;
}

// A String the Ruby version would append to its UTF-8 buffer without raising
// or changing the buffer's encoding. Every String whose bytes are written is
// checked here first, so it also tracks whether the output is still 7-bit.
static inline int compatible_string(output_t *o, VALUE s) {
	// Growing the output would move the bytes while they're being read.
	if (s == o->string) return 0;
	int index = ENCODING_GET(s);
	int coderange = rb_enc_str_coderange(s);
	if (coderange == ENC_CODERANGE_7BIT) return index == utf8_index || index == usascii_index || rb_enc_asciicompat(rb_enc_from_index(index));
	if (coderange == ENC_CODERANGE_BROKEN) return 0;
	o->ascii_only = 0;
	return index == utf8_index;
}

static inline int plain_string_p(VALUE v) {
	return RB_TYPE_P(v, T_STRING) && RBASIC_CLASS(v) == rb_cString;
}

static inline int plain_hash_p(VALUE v) {
	return RB_TYPE_P(v, T_HASH) && RBASIC_CLASS(v) == rb_cHash;
}

static inline int plain_array_p(VALUE v) {
	return RB_TYPE_P(v, T_ARRAY) && RBASIC_CLASS(v) == rb_cArray;
}

// The bytes of a String or Symbol key, and whether `_` becomes `-`.
static int key_bytes(output_t *o, VALUE k, const char **p, long *n, int *dasherize) {
	VALUE s;
	if (SYMBOL_P(k)) {
		s = rb_sym2str(k);
		*dasherize = 1;
	} else if (plain_string_p(k)) {
		s = k;
		*dasherize = 0;
	} else {
		return 0;
	}
	if (!compatible_string(o, s)) return 0;
	*p = RSTRING_PTR(s);
	*n = RSTRING_LEN(s);
	return 1;
}

static inline int unsafe_name_char_p(unsigned char c) {
	switch (c) {
		case '<': case '>': case '&': case '"': case '\'': case '/': case '=':
		case ' ': case '\t': case '\n': case '\v': case '\f': case '\r': case 0:
			return 1;
		default:
			return 0;
	}
}

// Integer and Float values. Strings and Symbols are handled by the callers
// because the two differ in whether `_` is dasherized.
static int put_number(output_t *o, VALUE v) {
	if (FIXNUM_P(v)) {
		long l = FIX2LONG(v);
		unsigned long u = l < 0 ? 0UL - (unsigned long)l : (unsigned long)l;
		char digits[24], *end = digits + sizeof digits, *q = end;
		do {
			*--q = (char)('0' + u % 10);
			u /= 10;
		} while (u);
		if (l < 0) *--q = '-';
		put(o, q, end - q);
		return 1;
	}

	VALUE s;
	if (RB_TYPE_P(v, T_BIGNUM) && RBASIC_CLASS(v) == rb_cInteger) {
		s = rb_big2str(v, 10);
	} else if (RB_FLOAT_TYPE_P(v)) {
		s = rb_funcall(v, id_to_s, 0);
		if (!plain_string_p(s) || !compatible_string(o, s) || memchr(RSTRING_PTR(s), '"', RSTRING_LEN(s))) return 0;
	} else {
		return 0;
	}
	put(o, RSTRING_PTR(s), RSTRING_LEN(s));
	RB_GC_GUARD(s);
	return 1;
}

static inline int safe_value_p(VALUE v) {
	return RB_TYPE_P(v, T_OBJECT) && RBASIC_CLASS(v) == safe_value_class;
}

static int put_scalar(output_t *o, VALUE v) {
	if (safe_value_p(v)) {
		// Only a String nothing else can see is written while Ruby code of the app's could run.
		if (o->shared) return 0;
		VALUE s = rb_funcall(v, id_to_s, 0);
		if (!plain_string_p(s) || !compatible_string(o, s)) return 0;
		put_value(o, RSTRING_PTR(s), RSTRING_LEN(s), 0);
		RB_GC_GUARD(s);
		return 1;
	}
	if (plain_string_p(v)) {
		if (!compatible_string(o, v)) return 0;
		put_value(o, RSTRING_PTR(v), RSTRING_LEN(v), 0);
		RB_GC_GUARD(v);
		return 1;
	}
	if (SYMBOL_P(v)) {
		VALUE s = rb_sym2str(v);
		if (!compatible_string(o, s)) return 0;
		put_value(o, RSTRING_PTR(s), RSTRING_LEN(s), 1);
		RB_GC_GUARD(s);
		return 1;
	}
	return put_number(o, v);
}

// generate_nested_tokens, written from `start`. Emptiness is relative to `start`.
static int put_tokens(output_t *o, VALUE tokens, long start) {
	if (++o->depth > MAX_DEPTH) return 0;

	for (long i = 0, length = RARRAY_LEN(tokens); i < length; i++) {
		VALUE token = rb_ary_entry(tokens, i);
		if (!RTEST(token)) continue;

		if (plain_array_p(token)) {
			if (RARRAY_LEN(token) == 0) continue;
			long mark = o->length;
			if (mark > start) put_char(o, ' ');
			long inner = o->length;
			if (!put_tokens(o, token, inner)) return 0;
			if (o->length == inner) o->length = mark;
			continue;
		}

		if (o->length > start) put_char(o, ' ');
		if (!put_scalar(o, token)) return 0;
	}

	o->depth--;
	return 1;
}

static int put_nested(output_t *o, VALUE hash, long prefix_length);
static int unsafe_attribute_p(const char *p, long n);
static int reference_kind(const char *p, long n);

// What REF_ATTRIBUTES and REF_LIST_ATTRIBUTES make of a normalised name.
#define NOT_REFERENCE 0
#define REFERENCE 1
#define REFERENCE_LIST 2
// `data`, a reference unless its value is a Hash, which expands into `data-*` attributes.
#define DATA_REFERENCE 3

// What the top-level checks make of a name.
typedef struct {
	// Falls back unless the value is a SafeValue: event handlers and unsafe attributes.
	unsigned char unsafe;
	// Always falls back.
	unsigned char ruby;
	unsigned char reference;
	// Has a character that's unsafe in a name, which nested names can't have at all.
	unsigned char unsafe_char;
	unsigned char colon;
	// How many bytes are `a-z`, `A-Z` or `-`.
	long normalized_length;
} name_checks_t;

// The top-level checks on a name's bytes, which are written dasherized to `name`.
// Returns 0 for names that aren't ASCII, which Ruby normalises with Unicode.
static int check_name(VALUE k, const char *p, long n, int dasherize, char *name, name_checks_t *checks) {
	char normalized[NORMALIZED_CAPACITY];
	long normalized_length = 0;
	// The normalised local name, after the last `:`, which decides whether it's a reference.
	char local[NORMALIZED_CAPACITY];
	long local_length = 0;
	int simple = n > 0, unsafe_char = 0, has_dash = 0;

	for (long i = 0; i < n; i++) {
		unsigned char c = (dasherize && p[i] == '_') ? '-' : (unsigned char)p[i];
		if (c >= 0x80) return 0;
		name[i] = c;
		if (!((c >= 'a' && c <= 'z') || c == '-')) simple = 0;
		if (unsafe_name_char_p(c)) unsafe_char = 1;
		if (c == ':') local_length = 0;
		unsigned char lower = (c >= 'A' && c <= 'Z') ? c + 32 : c;
		if ((lower >= 'a' && lower <= 'z') || lower == '-') {
			if (lower == '-') has_dash = 1;
			if (normalized_length < NORMALIZED_CAPACITY) normalized[normalized_length] = lower;
			normalized_length++;
			if (local_length < NORMALIZED_CAPACITY) local[local_length] = lower;
			local_length++;
		}
	}

	checks->unsafe = (normalized_length > 2 && normalized[0] == 'o' && normalized[1] == 'n' && !has_dash) ||
		(normalized_length <= NORMALIZED_CAPACITY && unsafe_attribute_p(normalized, normalized_length));
	checks->ruby = n == 0 || (!simple && unsafe_char) || (n == 2 && (name[0] | 32) == 'i' && (name[1] | 32) == 'd' && k != sym_id);
	checks->reference = local_length <= NORMALIZED_CAPACITY ? reference_kind(local, local_length) : NOT_REFERENCE;
	checks->unsafe_char = unsafe_char;
	checks->colon = memchr(name, ':', n) != NULL;
	checks->normalized_length = normalized_length;
	return 1;
}

#define NAME_CACHE_BITS 10
#define NAME_CACHE_SIZE (1 << NAME_CACHE_BITS)
#define NAME_CACHE_PROBES 4
#define CACHED_NAME_CAPACITY 64

// A static Symbol's checked name. Static Symbols live forever, so an entry is
// never stale. Entries are written once, before they're published, and never
// freed, so any Ractor can read them without a lock.
typedef struct {
	VALUE symbol;
	name_checks_t checks;
	long length;
	char name[CACHED_NAME_CAPACITY];
} cached_name_t;

static cached_name_t *name_cache[NAME_CACHE_SIZE];

// The cached name for a static Symbol, or NULL if it can't be cached.
static const cached_name_t *cached_name(VALUE k) {
	// A Symbol's low bits are its kind of name, the same for most keys, so the index comes from the product's high bits.
	size_t hash = (size_t)(((uint64_t)k * 0x9E3779B97F4A7C15ULL) >> (64 - NAME_CACHE_BITS));
	size_t index = 0;
	cached_name_t *entry = NULL;

	for (int i = 0; i < NAME_CACHE_PROBES; i++) {
		index = (hash + i) & (NAME_CACHE_SIZE - 1);
		entry = RUBY_ATOMIC_PTR_LOAD(name_cache[index]);
		if (!entry) break;
		if (entry->symbol == k) return entry;
	}
	if (entry) return NULL;

	// Names that aren't 7-bit are left uncached, so cached names never change the output's coderange.
	VALUE s = rb_sym2str(k);
	long n = RSTRING_LEN(s);
	if (n > CACHED_NAME_CAPACITY || rb_enc_str_coderange(s) != ENC_CODERANGE_7BIT || !rb_enc_asciicompat(rb_enc_get(s))) return NULL;

	entry = malloc(sizeof(cached_name_t));
	if (!entry) return NULL;
	entry->symbol = k;
	entry->length = n;
	int checked = check_name(k, RSTRING_PTR(s), n, 1, entry->name, &entry->checks);
	RB_GC_GUARD(s);
	if (!checked) {
		free(entry);
		return NULL;
	}

	cached_name_t *existing = RUBY_ATOMIC_PTR_CAS(name_cache[index], NULL, entry);
	if (existing) {
		free(entry);
		return existing->symbol == k ? existing : NULL;
	}
	return entry;
}


// Whether Ruby must check a nested name joined to its base: it normalises to
// an unsafe name, such as `http-equiv`, or isn't ASCII, which Ruby downcases.
static int nested_name_needs_ruby_p(const char *name, long n) {
	// With a namespace prefix, the local name could be a reference, which Ruby refuses.
	if (memchr(name, ':', n)) return 1;

	char normalized[NORMALIZED_CAPACITY];
	long normalized_length = 0;

	for (long i = 0; i < n; i++) {
		unsigned char c = (unsigned char)name[i];
		if (c >= 0x80) return 1;
		unsigned char lower = (c >= 'A' && c <= 'Z') ? c + 32 : c;
		if ((lower >= 'a' && lower <= 'z') || lower == '-') {
			if (normalized_length == NORMALIZED_CAPACITY) return 0;
			normalized[normalized_length++] = lower;
		}
	}

	return unsafe_attribute_p(normalized, normalized_length);
}

static int nested_each(VALUE k, VALUE v, VALUE arg) {
	nested_t *nested = (nested_t *)arg;
	output_t *o = nested->output;
	if (!RTEST(v)) return ST_CONTINUE;

	long length;
	if (k == sym_underscore) {
		length = nested->prefix_length - 1;
		// The base on its own is a name too, which Ruby checks as it emits it.
		if (!safe_value_p(v) && nested_name_needs_ruby_p(o->prefix, length)) goto fallback;
	} else {
		const cached_name_t *cached = STATIC_SYM_P(k) ? cached_name(k) : NULL;
		char *name = o->prefix + nested->prefix_length;
		long n;
		if (cached) {
			n = cached->length;
			if (cached->checks.unsafe_char || n > PREFIX_CAPACITY - 1 - nested->prefix_length) goto fallback;
			memcpy(name, cached->name, n);
			length = nested->prefix_length + n;
			// The joined name has the prefix's `-`, so the only unsafe name it can normalise to is `http-equiv`.
			if (!safe_value_p(v) && (nested->prefix_needs_ruby || cached->checks.colon ||
				(nested->prefix_normalized_length + cached->checks.normalized_length == 10 && nested_name_needs_ruby_p(o->prefix, length)))) goto fallback;
		} else {
			const char *p;
			int dasherize;
			if (!key_bytes(o, k, &p, &n, &dasherize)) goto fallback;
			if (n > PREFIX_CAPACITY - 1 - nested->prefix_length) goto fallback;
			for (long i = 0; i < n; i++) {
				if (unsafe_name_char_p(p[i])) goto fallback;
				name[i] = (dasherize && p[i] == '_') ? '-' : p[i];
			}
			length = nested->prefix_length + n;
			if (!safe_value_p(v) && nested_name_needs_ruby_p(o->prefix, length)) goto fallback;
		}
	}

	if (v == Qtrue) {
		put_name(o, o->prefix, length, 0);
	} else if (plain_hash_p(v)) {
		o->prefix[length] = '-';
		if (!put_nested(o, v, length + 1)) goto fallback;
	} else if (plain_array_p(v)) {
		long mark = o->length;
		put_name(o, o->prefix, length, 1);
		long start = o->length;
		if (!put_tokens(o, v, start)) goto fallback;
		if (o->length == start) o->length = mark;
		else put_char(o, '"');
	} else {
		put_name(o, o->prefix, length, 1);
		if (!put_scalar(o, v)) goto fallback;
		put_char(o, '"');
	}
	return ST_CONTINUE;

fallback:
	nested->fallback = 1;
	return ST_STOP;
}

static int put_nested(output_t *o, VALUE hash, long prefix_length) {
	if (++o->depth > MAX_DEPTH) return 0;
	nested_t nested = { o, prefix_length, 0, 0, 0 };
	for (long i = 0; i < prefix_length; i++) {
		unsigned char c = (unsigned char)o->prefix[i];
		if (c == ':' || c >= 0x80) nested.prefix_needs_ruby = 1;
		if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '-') nested.prefix_normalized_length++;
	}
	rb_hash_foreach(hash, nested_each, (VALUE)&nested);
	o->depth--;
	return !nested.fallback;
}

typedef struct {
	output_t *output;
	long start;
	int fallback;
} styles_t;

// One `property: value;` from generate_styles with a Hash. Ruby checks the
// key before it skips a nil value, so the key is checked first here too.
static int style_each(VALUE k, VALUE v, VALUE arg) {
	styles_t *styles = (styles_t *)arg;
	output_t *o = styles->output;

	VALUE property;
	int dasherize;
	if (SYMBOL_P(k)) {
		property = rb_sym2str(k);
		dasherize = 1;
	} else if (plain_string_p(k)) {
		property = k;
		dasherize = 0;
	} else {
		goto fallback;
	}
	if (!compatible_string(o, property)) goto fallback;

	if (!RTEST(v)) return ST_CONTINUE;

	if (o->length > styles->start) put_char(o, ' ');
	put_value(o, RSTRING_PTR(property), RSTRING_LEN(property), dasherize);
	RB_GC_GUARD(property);
	PUT_LITERAL(o, ": ");
	if (!put_scalar(o, v)) goto fallback;
	put_char(o, ';');
	return ST_CONTINUE;

fallback:
	styles->fallback = 1;
	return ST_STOP;
}

// generate_styles with a Hash, written from `start`.
static int put_style_hash(output_t *o, VALUE hash, long start) {
	styles_t styles = { o, start, 0 };
	rb_hash_foreach(hash, style_each, (VALUE)&styles);
	return !styles.fallback;
}

// A String or safe value from a style Array, with `;` added unless it ends with one.
static void put_declaration(output_t *o, VALUE declaration, long start) {
	const char *p = RSTRING_PTR(declaration);
	long n = RSTRING_LEN(declaration);
	int terminated = n > 0 && p[n - 1] == ';';

	if (o->length > start) put_char(o, ' ');
	put_value(o, p, n, 0);
	RB_GC_GUARD(declaration);
	if (!terminated) put_char(o, ';');
}

// generate_styles with an Array, written from `start`. Like Array#each, the
// length is read on every iteration.
static int put_style_array(output_t *o, VALUE declarations, long start) {
	for (long i = 0; i < RARRAY_LEN(declarations); i++) {
		VALUE declaration = RARRAY_AREF(declarations, i);
		if (!RTEST(declaration)) continue;

		if (plain_string_p(declaration)) {
			if (!compatible_string(o, declaration)) return 0;
			if (RSTRING_LEN(declaration) == 0) continue;
			put_declaration(o, declaration, start);
		} else if (safe_value_p(declaration)) {
			if (o->shared) return 0;
			VALUE value = rb_funcall(declaration, id_to_s, 0);
			if (!plain_string_p(value) || !compatible_string(o, value)) return 0;
			put_declaration(o, value, start);
		} else if (plain_hash_p(declaration)) {
			long mark = o->length;
			if (mark > start) put_char(o, ' ');
			long inner = o->length;
			if (!put_style_hash(o, declaration, inner)) return 0;
			if (o->length == inner) o->length = mark;
		} else {
			return 0;
		}
	}
	return 1;
}

static int reference_kind(const char *p, long n) {
	switch (n) {
		case 2: return (memcmp(p, "to", 2) == 0 || memcmp(p, "by", 2) == 0) ? REFERENCE : NOT_REFERENCE;
		case 3: return memcmp(p, "src", 3) == 0 ? REFERENCE : NOT_REFERENCE;
		case 4:
			if (memcmp(p, "data", 4) == 0) return DATA_REFERENCE;
			return (memcmp(p, "href", 4) == 0 || memcmp(p, "ping", 4) == 0 || memcmp(p, "from", 4) == 0) ? REFERENCE : NOT_REFERENCE;
		case 6:
			if (memcmp(p, "values", 6) == 0) return REFERENCE_LIST;
			return (memcmp(p, "action", 6) == 0 || memcmp(p, "lowsrc", 6) == 0 || memcmp(p, "dynsrc", 6) == 0) ? REFERENCE : NOT_REFERENCE;
		case 9: return memcmp(p, "xlinkhref", 9) == 0 ? REFERENCE : NOT_REFERENCE;
		case 10: return (memcmp(p, "formaction", 10) == 0 || memcmp(p, "background", 10) == 0) ? REFERENCE : NOT_REFERENCE;
		default: return NOT_REFERENCE;
	}
}

static int unsafe_attribute_p(const char *p, long n) {
	switch (n) {
		case 6: return memcmp(p, "srcdoc", 6) == 0;
		case 7: return memcmp(p, "sandbox", 7) == 0;
		case 10: return memcmp(p, "http-equiv", 10) == 0;
		default: return 0;
	}
}

// unsafe_reference? (or unsafe_reference_list? for a list) on the value written
// from `start`. The cheap check is the same one the Ruby version makes; anything
// it can't rule out goes to Ruby. Returns -1 if the caller's String was changed
// or copied by then, as another thread could, so nothing after it can be trusted.
static int unsafe_reference_p(output_t *o, long start, int kind) {
	const char *p = o->ptr + start;
	long n = o->length - start;
	if (!memchr(p, '&', n) && !(memchr(p, ':', n) && (memchr(p, 'j', n) || memchr(p, 'J', n)))) return 0;
	ID check = kind == REFERENCE_LIST ? id_unsafe_reference_list_p : id_unsafe_reference_p;
	int unsafe = RTEST(rb_funcall(o->receiver, check, 1, rb_utf8_str_new(p, n)));

	if (o->shared) {
		rb_str_modify(o->string);
		if (RSTRING_PTR(o->string) != o->ptr || RSTRING_LEN(o->string) != o->start) return -1;
	}
	return unsafe;
}

// One attribute whose name has passed the top-level checks.
static int put_attribute(output_t *o, VALUE k, const char *name, long name_length, VALUE v, int reference) {
	if (reference && safe_value_p(v)) reference = 0;

	if (v == Qtrue) {
		put_name(o, name, name_length, 0);
		return 1;
	}

	int hash = plain_hash_p(v);

	if (k == sym_style && !reference && (hash || plain_array_p(v))) {
		long mark = o->length;
		put_name(o, name, name_length, 1);
		long start = o->length;
		if (!(hash ? put_style_hash(o, v, start) : put_style_array(o, v, start))) return 0;
		// generate_styles returns nil when there are no declarations.
		if (o->length == start) o->length = mark;
		else put_char(o, '"');
		return 1;
	}

	if (hash) {
		if (k == sym_style || reference || name_length + 1 > PREFIX_CAPACITY) return 0;
		memcpy(o->prefix, name, name_length);
		o->prefix[name_length] = '-';
		return put_nested(o, v, name_length + 1);
	}

	long mark = o->length;
	put_name(o, name, name_length, 1);
	long start = o->length;

	if (plain_array_p(v)) {
		if (k == sym_style || !put_tokens(o, v, start)) return 0;
		if (o->length == start) {
			// drop_reference? raises on the nil an empty token list produces.
			if (reference) return 0;
			o->length = mark;
			return 1;
		}
	} else if (!put_scalar(o, v)) {
		return 0;
	}

	int unsafe = reference ? unsafe_reference_p(o, start, reference) : 0;
	if (unsafe < 0) return 0;
	if (unsafe) {
		// Only safe values are never dropped, and Ruby decides for anything that's one.
		if (RTEST(rb_obj_is_kind_of(v, safe_value_class))) return 0;
		o->length = mark;
		return 1;
	}

	put_char(o, '"');
	return 1;
}

#define STACK_NAME_CAPACITY 256

// The name a top-level key is written as, or 0 if Ruby needs to decide. It's
// copied out of a String key so it can't move while the value is written.
static inline int top_level_name(output_t *o, VALUE k, char *stack_name, const char **name, long *n, name_checks_t *checks) {
	const cached_name_t *cached = STATIC_SYM_P(k) ? cached_name(k) : NULL;

	if (cached) {
		*name = cached->name;
		*n = cached->length;
		*checks = cached->checks;
		return 1;
	}

	const char *p;
	int dasherize;
	if (!key_bytes(o, k, &p, n, &dasherize) || *n > STACK_NAME_CAPACITY) return 0;
	*name = stack_name;
	return check_name(k, p, *n, dasherize, stack_name, checks);
}

static int top_level_each(VALUE k, VALUE v, VALUE arg) {
	nested_t *top = (nested_t *)arg;
	output_t *o = top->output;
	if (!RTEST(v)) return ST_CONTINUE;

	const char *name;
	long n;
	name_checks_t checks;
	char stack_name[STACK_NAME_CAPACITY];
	if (!top_level_name(o, k, stack_name, &name, &n, &checks)) goto fallback;

	if (checks.ruby) goto fallback;
	// Safe values may use event handler and other unsafe attribute names.
	if (checks.unsafe && !safe_value_p(v)) goto fallback;

	int reference = checks.reference;
	// Anything that isn't a plain Hash or a scalar falls back to Ruby anyway.
	if (reference == DATA_REFERENCE) reference = plain_hash_p(v) ? NOT_REFERENCE : REFERENCE;
	if (!put_attribute(o, k, name, n, v, reference)) goto fallback;
	return ST_CONTINUE;

fallback:
	top->fallback = 1;
	return ST_STOP;
}

// The serialised attributes, or Qundef to fall back.
static VALUE generate(VALUE receiver, VALUE attributes) {
	if (!plain_hash_p(attributes)) return Qundef;
	output_t o;
	// Most attributes fit in about 48 bytes. Up to a few hundred, the String is still embedded in its slot.
	long size = (long)RHASH_SIZE(attributes);
	output_init(&o, receiver, size < 12 ? 32 + size * 48 : 600);
	nested_t top = { &o, 0, 0, 0, 0 };
	rb_hash_foreach(attributes, top_level_each, (VALUE)&top);
	return top.fallback ? Qundef : output_finish(&o);
}

// Phlex::Native::SerializedAttributes.fetch(attributes) { generate in Ruby }
// generate_attributes itself isn't prepended, so a fallback doesn't run the C twice.
static VALUE native_fetch(VALUE self, VALUE attributes) {
	// The block loads Phlex::SGML::Attributes, which prepends Phlex::Native::Attributes.
	if (NIL_P(attributes_module)) return rb_yield_values(0);

	VALUE result = generate(attributes_module, attributes);
	return result == Qundef ? rb_yield_values(0) : result;
}

// Phlex::Native::Attributes.prepended(base), called once when attributes.rb
// loads, so the constants are set before anything reads them and no Ractor
// ever writes them.
static VALUE native_prepended(VALUE self, VALUE base) {
	VALUE sgml = rb_const_get(rb_const_get(rb_cObject, id_Phlex), id_SGML);
	safe_object_module = rb_const_get(sgml, id_SafeObject);
	safe_value_class = rb_const_get(sgml, id_SafeValue);
	rb_gc_register_mark_object(safe_object_module);
	rb_gc_register_mark_object(safe_value_class);

	VALUE attributes = rb_const_get(sgml, id_Attributes);
	rb_gc_register_mark_object(attributes);
	attributes_module = attributes;

	return rb_call_super(1, &base);
}

static VALUE serialize_validated(VALUE self, int argc, VALUE *argv, int reference) {
	rb_check_arity(argc, 3, 3);
	VALUE k = argv[0], name = argv[1], v = argv[2];
	if (!RTEST(v)) return empty_string;
	if (!plain_string_p(name)) return rb_call_super(argc, argv);

	output_t o;
	output_init(&o, self, 64);
	if (!compatible_string(&o, name)) return rb_call_super(argc, argv);
	char stack_name[256];
	long n = RSTRING_LEN(name);
	if (n > (long)sizeof stack_name) return rb_call_super(argc, argv);
	memcpy(stack_name, RSTRING_PTR(name), n);

	// The compiler only calls reference_attribute for reference names, but
	// which kind of reference this is depends on the name, which Ruby
	// normalises with a Unicode-aware downcase.
	if (reference) {
		char normalized[NORMALIZED_CAPACITY];
		long normalized_length = 0;
		for (long i = 0; i < n; i++) {
			unsigned char c = (unsigned char)stack_name[i];
			if (c >= 0x80) return rb_call_super(argc, argv);
			// As in Ruby, only the local name, after the last `:`, counts.
			if (c == ':') normalized_length = 0;
			unsigned char lower = (c >= 'A' && c <= 'Z') ? c + 32 : c;
			if ((lower >= 'a' && lower <= 'z') || lower == '-') {
				if (normalized_length < NORMALIZED_CAPACITY) normalized[normalized_length] = lower;
				normalized_length++;
			}
		}
		if (normalized_length == 6 && memcmp(normalized, "values", 6) == 0) reference = REFERENCE_LIST;
	}

	if (!put_attribute(&o, k, stack_name, n, v, reference)) return rb_call_super(argc, argv);
	// A dropped reference returns the literal "" in Ruby.
	if (reference && o.length == 0) return empty_string;
	return output_finish(&o);
}

// Phlex::SGML::Attributes.attribute(k, name, v)
static VALUE native_attribute(int argc, VALUE *argv, VALUE self) {
	return serialize_validated(self, argc, argv, 0);
}

// Phlex::SGML::Attributes.reference_attribute(k, name, v)
static VALUE native_reference_attribute(int argc, VALUE *argv, VALUE self) {
	return serialize_validated(self, argc, argv, 1);
}

// Phlex::Native.escape_value(v), as Phlex::SGML::Attributes.escape_value: the
// String itself when there's nothing to escape.
static VALUE native_escape_value(VALUE self, VALUE v) {
	if (!plain_string_p(v)) goto fallback;
	int index = ENCODING_GET(v);
	if (index != utf8_index && index != usascii_index) goto fallback;

	const char *p = RSTRING_PTR(v);
	long n = RSTRING_LEN(v);
	long i = special_index(p, n, 0);
	if (i == n) return v;

	// Ruby decides what escaping a broken String does.
	int coderange = rb_enc_str_coderange(v);
	if (coderange != ENC_CODERANGE_7BIT && coderange != ENC_CODERANGE_VALID) goto fallback;

	long growth = escaped_growth(p + i, n - i);
	if (growth > LONG_MAX - n) RAISE_TOO_BIG();
	output_t o;
	output_init(&o, self, n + growth);
	put_value(&o, RSTRING_PTR(v), n, 0);
	VALUE result = output_finish(&o);
	ENCODING_SET_INLINED(result, index);
	ENC_CODERANGE_SET(result, coderange);
	RB_GC_GUARD(v);
	return result;

fallback:
	return rb_funcall(attributes_module, id_escape_value, 1, v);
}

#if defined(PHLEX_SSE2)
// The index of the first byte ERB would escape in the 16 at `p`, or 16.
static inline long text_index_16(const char *p) {
	__m128i bytes = _mm_loadu_si128((const __m128i *)p);
	__m128i quotes = _mm_cmpeq_epi8(bytes, _mm_set1_epi8('"'));
	__m128i angles = _mm_cmpeq_epi8(_mm_or_si128(bytes, _mm_set1_epi8(2)), _mm_set1_epi8('>'));
	// `&` and `'` differ only in bit 0.
	__m128i others = _mm_cmpeq_epi8(_mm_or_si128(bytes, _mm_set1_epi8(1)), _mm_set1_epi8('\''));
	unsigned mask = (unsigned)_mm_movemask_epi8(_mm_or_si128(quotes, _mm_or_si128(angles, others)));
	return mask ? __builtin_ctz(mask) : 16;
}
#elif defined(PHLEX_NEON)
// The index of the first byte ERB would escape in the 16 at `p`, or 16.
static inline long text_index_16(const char *p) {
	// Each special byte has a different low nibble. For every other nibble
	// the candidate has a different low nibble, so it can never match.
	const uint8x16_t candidates = { 1, 0, '"', 0, 0, 0, '&', '\'', 0, 0, 0, 0, '<', 0, '>', 0 };
	uint8x16_t bytes = vld1q_u8((const uint8_t *)p);
	uint8x16_t hits = vceqq_u8(bytes, vqtbl1q_u8(candidates, vandq_u8(bytes, vdupq_n_u8(15))));
	uint64_t mask = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(hits), 4)), 0);
	return mask ? __builtin_ctzll(mask) >> 2 : 16;
}
#endif

static inline uint64_t swar_text_64(const char *p) {
	const uint64_t ones = 0x0101010101010101ULL;
	uint64_t word;
	memcpy(&word, p, 8);
	return SWAR_HAS_ZERO(word ^ (ones * '"'), ones) | SWAR_HAS_ZERO((word | (ones * 2)) ^ (ones * '>'), ones) | SWAR_HAS_ZERO((word | ones) ^ (ones * '\''), ones);
}

static inline uint32_t swar_text_32(const char *p) {
	const uint32_t ones = 0x01010101U;
	uint32_t word;
	memcpy(&word, p, 4);
	return SWAR_HAS_ZERO(word ^ (ones * '"'), ones) | SWAR_HAS_ZERO((word | (ones * 2)) ^ (ones * '>'), ones) | SWAR_HAS_ZERO((word | ones) ^ (ones * '\''), ones);
}

// Text also escapes ampersands and single quotes. Find the first byte
// ERB would escape so unchanged strings can be appended as they are.
// As in special_index, the last read overlaps bytes already checked.
static inline long text_index(const char *p, long n) {
	long i = 0;

#if defined(PHLEX_SSE2) || defined(PHLEX_NEON)
	if (n >= 16) {
		for (; n - i >= 16; i += 16) {
			long index = text_index_16(p + i);
			if (index < 16) return i + index;
		}
		return i == n ? n : n - 16 + text_index_16(p + n - 16);
	}
#endif

	if (n >= 8) {
		for (; n - i >= 8; i += 8) {
			if (swar_text_64(p + i)) break;
		}
		if (n - i < 8) {
			if (i == n || !swar_text_64(p + n - 8)) return n;
			i = n - 8;
		}
	} else if (n >= 4) {
		if (!(swar_text_32(p) | swar_text_32(p + n - 4))) return n;
	}

	for (; i < n; i++) {
		unsigned char c = (unsigned char)p[i];
		if (c == '"' || c == '&' || c == '\'' || ANGLE_P(c)) break;
	}
	return i;
}

// Append the same text as buffer << Phlex::Escape.html_escape(text).
// As in ERB, each byte expands to at most six bytes (&quot;). ALLOCV keeps
// short results on the stack and lets Ruby manage larger allocations.
static VALUE native_append_text(VALUE self, VALUE buffer, VALUE text) {
	if (!plain_string_p(buffer) || !plain_string_p(text) ||
			ENCODING_GET(buffer) != utf8_index ||
			(ENCODING_GET(text) != utf8_index && rb_enc_str_coderange(text) != ENC_CODERANGE_7BIT) ||
			RSTRING_LEN(text) >= LONG_MAX / 6) {
		VALUE escape = rb_const_get(rb_const_get(rb_cObject, id_Phlex), id_Escape);
		VALUE escaped = rb_funcallv_public(escape, id_html_escape, 1, &text);
		return rb_funcallv_public(buffer, id_append, 1, &escaped);
	}

	long n = RSTRING_LEN(text);
	long i = text_index(RSTRING_PTR(text), n);
	if (i == n) return rb_str_append(buffer, text);

	VALUE tmp;
	char *escaped = ALLOCV_N(char, tmp, i + (n - i) * 6);
	const char *p = RSTRING_PTR(text);
	copy(escaped, p, i);
	char *out = escaped + i;

	while (i < n) {
		switch (p[i]) {
			case '"': memcpy(out, "&quot;", 6); out += 6; break;
			case '&': memcpy(out, "&amp;", 5); out += 5; break;
			case '\'': memcpy(out, "&#39;", 5); out += 5; break;
			case '<': memcpy(out, "&lt;", 4); out += 4; break;
			case '>': memcpy(out, "&gt;", 4); out += 4; break;
			default: {
				long run = 1 + text_index(p + i + 1, n - i - 1);
				copy(out, p + i, run);
				out += run;
				i += run;
				continue;
			}
		}
		i++;
	}

	rb_enc_str_buf_cat(buffer, escaped, out - escaped, rb_utf8_encoding());
	ALLOCV_END(tmp);
	return buffer;
}

// How append_attributes writes the value after each of these, matching
// MethodCompiler::NATIVE_KINDS. The rest are the kinds of reference above.
#define KIND_ATTRIBUTE NOT_REFERENCE
#define KIND_STYLE 4
#define KIND_TEXT 5
#define KIND_SPLAT 6

typedef struct {
	output_t *output;
	VALUE splat;
	int argc;
	VALUE *argv;
	int repeated;
} explicit_t;

// Whether a splatted key could replace one of the attributes before it, or
// another splatted key, as equal Strings compared by identity would.
static int splatted_key_each(VALUE k, VALUE v, VALUE arg) {
	explicit_t *explicit = (explicit_t *)arg;
	const char *name;
	long n;
	name_checks_t checks;
	char stack_name[STACK_NAME_CAPACITY];
	if (!SYMBOL_P(k) && RTEST(rb_funcall(explicit->splat, id_compare_by_identity_p, 0))) goto repeated;
	if (!top_level_name(explicit->output, k, stack_name, &name, &n, &checks)) goto repeated;

	for (int i = 0; i < explicit->argc; i++) {
		if (!FIXNUM_P(explicit->argv[i])) continue;
		VALUE earlier = explicit->argv[i + 1];
		i += 2;
		if (RB_TYPE_P(earlier, T_STRING) && RSTRING_LEN(earlier) == n && memcmp(RSTRING_PTR(earlier), name, n) == 0) goto repeated;
	}
	return ST_CONTINUE;

repeated:
	explicit->repeated = 1;
	return ST_STOP;
}

static int put_argument(output_t *o, int kind, VALUE name, VALUE v) {
	if (kind == KIND_TEXT) {
		if (!plain_string_p(v) || !compatible_string(o, v)) return 0;
		put_value(o, RSTRING_PTR(v), RSTRING_LEN(v), 0);
		return 1;
	}

	if (kind == DATA_REFERENCE) kind = plain_hash_p(v) ? KIND_ATTRIBUTE : REFERENCE;
	if (!RTEST(v)) return 1;
	if (!plain_string_p(name) || !compatible_string(o, name)) return 0;

	VALUE k = Qnil;
	if (kind == KIND_STYLE) {
		k = sym_style;
		kind = NOT_REFERENCE;
	}
	return put_attribute(o, k, RSTRING_PTR(name), RSTRING_LEN(name), v, kind);
}

static int ascii_p(const char *p, long n) {
	for (long i = 0; i < n; i++) {
		if (p[i] & 0x80) return 0;
	}
	return 1;
}

// Phlex::Native.append_attributes(buffer, *parts)
//
// Strings are appended as they are. An Integer is the kind of the value two
// after it, with the attribute's name between them. Returns false, having
// appended nothing, when Ruby needs to serialise any of it.
static VALUE native_append_attributes(int argc, VALUE *argv, VALUE self) {
	rb_check_arity(argc, 1, UNLIMITED_ARGUMENTS);
	VALUE buffer = argv[0];
	if (NIL_P(attributes_module) || !plain_string_p(buffer) || ENCODING_GET(buffer) != utf8_index) return Qfalse;

	int coderange = ENC_CODERANGE(buffer);
	rb_str_modify(buffer);

	output_t o;
	o.receiver = attributes_module;
	o.string = buffer;
	o.ptr = RSTRING_PTR(buffer);
	o.start = o.length = RSTRING_LEN(buffer);
	o.capacity = (long)rb_str_capacity(buffer);
	o.depth = 0;
	o.ascii_only = 1;
	o.shared = 1;

	int appended = 1;

	for (int i = 1; appended && i < argc; i++) {
		VALUE part = argv[i];

		if (!FIXNUM_P(part)) {
			appended = plain_string_p(part) && compatible_string(&o, part);
			if (appended) put(&o, RSTRING_PTR(part), RSTRING_LEN(part));
			continue;
		}

		if (argc - i < 3) rb_raise(rb_eArgError, "expected a name and a value after each kind");
		VALUE name = argv[i + 1], v = argv[i + 2];
		int kind = FIX2INT(part);

		if (kind == KIND_SPLAT) {
			appended = plain_hash_p(v);
			if (appended && RHASH_SIZE(v) > 0) {
				explicit_t explicit = { &o, v, i - 1, argv + 1, 0 };
				rb_hash_foreach(v, splatted_key_each, (VALUE)&explicit);
				nested_t top = { &o, 0, explicit.repeated, 0, 0 };
				if (!top.fallback) rb_hash_foreach(v, top_level_each, (VALUE)&top);
				appended = !top.fallback;
			}
		} else {
			appended = put_argument(&o, kind, name, v);
		}
		i += 2;
	}

	if (!appended) {
		// Setting the length it still has puts back the terminator that was written over.
		int unchanged = RSTRING_LEN(buffer) == o.start;
		rb_str_set_len(buffer, RSTRING_LEN(buffer));
		if (unchanged) ENC_CODERANGE_SET(buffer, coderange);
		return Qfalse;
	}

	rb_str_set_len(buffer, o.length);
	if (coderange == ENC_CODERANGE_7BIT) {
		// Something that wasn't ASCII may have been read and then left out.
		if (!o.ascii_only && !ascii_p(o.ptr + o.start, o.length - o.start)) coderange = ENC_CODERANGE_VALID;
		ENC_CODERANGE_SET(buffer, coderange);
	} else if (coderange == ENC_CODERANGE_VALID) {
		ENC_CODERANGE_SET(buffer, coderange);
	} else {
		ENC_CODERANGE_CLEAR(buffer);
	}

	RB_GC_GUARD(buffer);
	return Qtrue;
}

// Phlex::Native.append_content(buffer, content): an element's value, or false
// if Ruby needs to decide how it's output.
static VALUE native_append_content(VALUE self, VALUE buffer, VALUE content) {
	if (NIL_P(content)) return Qtrue;

	if (SYMBOL_P(content)) content = rb_sym2str(content);
	else if (!plain_string_p(content)) return Qfalse;

	native_append_text(self, buffer, content);
	return Qtrue;
}

void Init_phlex_native(void) {
	rb_ext_ractor_safe(true);

	id_to_s = rb_intern("to_s");
	id_escape_value = rb_intern("escape_value");
	id_unsafe_reference_p = rb_intern("unsafe_reference?");
	id_unsafe_reference_list_p = rb_intern("unsafe_reference_list?");
	id_compare_by_identity_p = rb_intern("compare_by_identity?");
	id_Phlex = rb_intern("Phlex");
	id_Escape = rb_intern("Escape");
	id_html_escape = rb_intern("html_escape");
	id_append = rb_intern("<<");
	id_SGML = rb_intern("SGML");
	id_Attributes = rb_intern("Attributes");
	id_SafeObject = rb_intern("SafeObject");
	id_SafeValue = rb_intern("SafeValue");
	sym_style = ID2SYM(rb_intern("style"));
	sym_id = ID2SYM(rb_intern("id"));
	sym_underscore = ID2SYM(rb_intern("_"));
	utf8_index = rb_utf8_encindex();
	usascii_index = rb_usascii_encindex();

	empty_string = rb_ractor_make_shareable(rb_utf8_str_new("", 0));
	rb_gc_register_mark_object(empty_string);

	VALUE mNative = rb_define_module_under(rb_define_module("Phlex"), "Native");
	rb_define_singleton_method(mNative, "append_text", native_append_text, 2);
	rb_define_singleton_method(mNative, "append_attributes", native_append_attributes, -1);
	rb_define_singleton_method(mNative, "append_content", native_append_content, 2);
	rb_define_singleton_method(mNative, "escape_value", native_escape_value, 1);

	// Prepended to Phlex::SGML::Attributes' singleton class.
	VALUE mNativeAttributes = rb_define_module_under(mNative, "Attributes");
	rb_define_method(mNativeAttributes, "attribute", native_attribute, -1);
	rb_define_method(mNativeAttributes, "reference_attribute", native_reference_attribute, -1);
	rb_define_singleton_method(mNativeAttributes, "prepended", native_prepended, 1);

	VALUE mSerializedAttributes = rb_define_module_under(mNative, "SerializedAttributes");
	rb_define_singleton_method(mSerializedAttributes, "fetch", native_fetch, 1);
}
