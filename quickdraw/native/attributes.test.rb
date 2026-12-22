# frozen_string_literal: true

return unless defined?(Phlex::Native)

require "attribute_generators"

class NativeAttributesTest < Quickdraw::Test
	Attributes = Phlex::SGML::Attributes
	StringSubclass = Class.new(String)
	HashSubclass = Class.new(Hash)
	ArraySubclass = Class.new(Array)
	KELVIN_SIGN = [0x212A].pack("U")
	CAPITAL_I_WITH_DOT = [0x0130].pack("U")

	safe_object_string = +"javascript:alert(1)"
	safe_object_string.extend(Phlex::SGML::SafeObject)

	singleton_hash = { title: "x" }
	def singleton_hash.each = yield(:title, "y")

	cyclic_array = []
	cyclic_array << cyclic_array

	cyclic_hash = {}
	cyclic_hash[:_] = cyclic_hash

	KEYS = [
		:id,
		:class,
		:href,
		:src,
		:action,
		:formaction,
		:xlink_href,
		:data,
		:aria,
		:title,
		:type,
		:disabled,
		:style,
		:onclick,
		:srcdoc,
		:sandbox,
		:http_equiv,
		:foo_bar,
		:_,
		:on,
		:one,
		:"on-x",
		:BACKGROUND,
		:ID,
		:Id,
		:i_d,
		:http,
		:equiv,
		:HTTP_EQUIV,
		:"x y",
		:"a=b",
		:"xlink:href",
		"id",
		"ID",
		"style",
		"data-x",
		"Href",
		"formAction",
		"x y",
		"a<b",
		"a\"b",
		"xlink:href",
		"",
		"_",
		"on_click",
		"é",
		"#{KELVIN_SIGN}ey",
		"#{CAPITAL_I_WITH_DOT}d",
		"\xff",
		"\xff".b,
		"a".encode("UTF-16LE"),
		"plain".encode("Shift_JIS"),
		"a" * 300,
		("b" * 300).to_sym,
		StringSubclass.new("title"),
		1,
		nil,
	].freeze

	SCALARS = [
		"",
		"a",
		"a b",
		"post_42",
		"/posts/1",
		"/search?q=ruby&page=2",
		"javascript:alert(1)",
		"JavaScript:x",
		"java&#115;cript:x",
		"jav&#x61;script:x",
		"javascr#{CAPITAL_I_WITH_DOT}pt:x",
		"&colon;",
		"say \"hi\"",
		"\"",
		"x\u0000y",
		"é",
		"\xff",
		"\xff".b,
		"\xff".dup.force_encoding("US-ASCII"),
		"é".encode("ISO-8859-1"),
		"a".encode("UTF-16LE"),
		"plain".encode("Shift_JIS"),
		"x" * 2000,
		"\"" * 100,
		:foo,
		:foo_bar,
		:"a\"b",
		:é_x,
		0,
		42,
		-7,
		2 ** 70,
		-(2 ** 70),
		1.5,
		-0.0,
		Float::INFINITY,
		Float::NAN,
		true,
		false,
		nil,
		Set[1, :a],
		Date.new(2020, 1, 1),
		Time.at(0).utc,
		Object.new,
		Phlex::SGML::SafeValue.new("s\"s"),
		Phlex::SGML::SafeValue.new("javascript:alert(1)"),
		Phlex::SGML::SafeValue.new("on_click_\xff"),
		Phlex::SGML::SafeValue.new(1),
		Phlex::SGML::SafeValue.new(""),
		Phlex::SGML::SafeValue.new("color: red;"),
		"color: red",
		"color: red;",
		";",
		:z_index,
		safe_object_string,
		StringSubclass.new("sub\"class"),
		HashSubclass[a: 1],
		ArraySubclass["a", "b"],
		singleton_hash,
		cyclic_array,
		cyclic_hash,
		[],
		{},
	].freeze

	def self.random_value(rng, depth)
		case rng.rand(10)
		when 0..5 then SCALARS.sample(random: rng)
		when 6, 7 then Array.new(rng.rand(5)) { (depth > 3) ? SCALARS.sample(random: rng) : random_value(rng, depth + 1) }
		else (depth > 3) ? "x" : random_hash(rng, depth + 1)
		end
	end

	def self.random_hash(rng, depth = 0)
		Array.new(rng.rand(5)) { [KEYS.sample(random: rng), random_value(rng, depth)] }.to_h
	end

	def self.outcome
		result = yield
		# The extension sets the coderange it knows, so a wrong one would show up in ascii_only?.
		[:returned, result.b, result.encoding, result.frozen?, result.ascii_only?, result.valid_encoding?]
	rescue Exception => e
		# Messages can include an object's address, which changes when the GC compacts.
		[:raised, e.class, e.message.b.gsub(/0x\h+/, "0x")]
	end

	def self.compare(method_name, *args)
		ruby = outcome { Attributes.instance_method(method_name).bind_call(Attributes, *args) }
		native = outcome { Attributes.public_send(method_name, *args) }
		{ method_name:, args:, ruby:, native: } unless ruby == native
	end

	def self.compare_fetch(attributes)
		ruby = outcome { Attributes.instance_method(:generate_attributes).bind_call(Attributes, attributes) }
		native = outcome { Phlex.__attribute_cache__.fetch(attributes) { Attributes.generate_attributes(attributes) } }
		{ method_name: :fetch, args: [attributes], ruby:, native: } unless ruby == native
	end

	APPENDED_NAMES = { id: 0, class: 0, title: 0, href: 1, src: 1, values: 2, data: 3, style: 4 }.freeze

	# Appends the pairs as compiled code does, then compares with Ruby's serialiser.
	# When it declines, the buffer must be exactly as it was.
	def self.compare_append(prefix, tag, explicit, splat = nil)
		buffer = prefix.dup
		buffer.ascii_only?
		before = outcome { buffer.dup }

		arguments = explicit.flat_map { |key, value| [APPENDED_NAMES.fetch(key), key.name, value] }
		arguments.push(6, nil, splat) unless splat.nil?

		native = begin
			Phlex::Native.append_attributes(buffer, tag, *arguments, ">")
		rescue Exception => e
			e
		end

		if native == true
			expected = outcome { prefix.dup << tag << Attributes.instance_method(:generate_attributes).bind_call(Attributes, { **explicit, **splat }) << ">" }
			actual = outcome { buffer }
		else
			expected = before
			actual = outcome { buffer }
		end

		{ prefix:, tag:, explicit:, splat:, native:, expected:, actual: } unless expected == actual
	end

	def self.random_append(rng)
		prefix = ["", "é", "\xFF", "x" * rng.rand(200), "é" * 2_000, "x".b, "\xFF".b, "x".encode("UTF-16LE"), StringSubclass.new("x")].sample(random: rng)
		explicit = APPENDED_NAMES.keys.sample(rng.rand(4), random: rng).to_h { |key| [key, random_value(rng, 1)] }
		splat = [nil, random_hash(rng), SCALARS.sample(random: rng), APPENDED_NAMES.keys.sample(2, random: rng).to_h { |key| [key, SCALARS.sample(random: rng)] }].sample(random: rng)

		compare_append(prefix, rng.rand(4).zero? ? "<é" : "<a", explicit, splat)
	end

	test "is prepended to Phlex::SGML::Attributes" do
		assert_equal Attributes.singleton_class.ancestors.first, Phlex::Native::Attributes
	end

	test "replaces the attribute cache" do
		assert_equal Phlex.__attribute_cache__, Phlex::Native::SerializedAttributes
	end

	if defined?(::Ractor)
		test "serialises attributes in another Ractor" do
			attributes = {
				href: "/search?q=a&page=2",
				src: "java&#115;cript:x",
				onclick: Phlex::SGML::SafeValue.new("go()"),
				style: { width: 1.5, z_index: 2 },
				class: ["a", :b_c],
				data: { x_y: 1 },
			}

			experimental = Warning[:experimental]
			Warning[:experimental] = false
			ractor = Ractor.new(attributes) do |attributes|
				[
					Phlex.__attribute_cache__.equal?(Phlex::Native::SerializedAttributes),
					Phlex.__attribute_cache__.fetch(attributes) { raise },
					Phlex::SGML::Attributes.reference_attribute(:href, "href", "javascript:x"),
				]
			end
			native, serialized, dropped = ractor.respond_to?(:value) ? ractor.value : ractor.take

			assert native
			assert_equal serialized, Attributes.instance_method(:generate_attributes).bind_call(Attributes, attributes)
			assert_equal dropped, ""
		ensure
			Warning[:experimental] = experimental
		end
	end

	# Values are scanned 16, 8 or 4 bytes at a time, with overlapping reads at the end.
	test "matches the Ruby implementation with escapes at every position" do
		mismatches = []

		(0..40).each do |length|
			mismatches << NativeAttributesTest.compare_fetch({ title: "a" * length, data: { x: :"#{'b' * length}" } })

			length.times do |position|
				['"', "<", ">", "_", "é"].each do |char|
					value = ("a" * length).tap { |v| v[position] = char }
					mismatches << NativeAttributesTest.compare_fetch({ title: value, data: { x: value.to_sym } })
					mismatches << NativeAttributesTest.compare(:attribute, :title, "title", value)
					mismatches << NativeAttributesTest.compare(:attribute, :title, "title", value.to_sym)
				end
			end
		end

		mismatches.compact!
		assert_equal mismatches.first(3), []
	end

	# More static Symbols than the extension caches names for, so some go uncached.
	NAMED_SYMBOLS = eval("%i[#{Array.new(3_000) { |i| "x#{i}_y onx#{i} ID#{i}:href#{i} srcdoc#{'_' * (i % 3)}" }.join(' ')}]")

	test "matches the Ruby implementation on many Symbol names" do
		mismatches = []

		2.times do
			NAMED_SYMBOLS.each_slice(5) do |keys|
				mismatches << NativeAttributesTest.compare_fetch(keys.to_h { |k| [k, "v"] })
				mismatches << NativeAttributesTest.compare_fetch({ data: keys.to_h { |k| [k, true] } })
				mismatches << NativeAttributesTest.compare_fetch({ http: { keys.first => "x" }, aria: { _: keys.last } })
			end
		end

		mismatches.compact!
		assert_equal mismatches.first(3), []
	end

	test "matches the Ruby implementation on nested names that join into unsafe ones" do
		mismatches = [
			{ http: { equiv: "refresh" } },
			{ HTTP: { Equiv: "refresh" } },
			{ http_: { equiv: "refresh" } },
			{ "http" => { equiv: "refresh" } },
			{ http: { "equiv" => "refresh" } },
			{ ht: { tp: { equiv: "refresh" } } },
			{ http: { equiv: { _: "refresh" } } },
			{ http: { equiv: Phlex::SGML::SafeValue.new("refresh") } },
			{ x: { http: { equiv: "refresh" } } },
			{ data: { srcdoc: "x", sandbox: "y" } },
			{ srcdoc: { _: "x" } },
			{ a: { "x:href": "javascript:alert(1)" } },
			{ a: { "x y": "z" } },
		].map { |attributes| NativeAttributesTest.compare_fetch(attributes) }

		assert_equal mismatches.compact, []
	end

	G = Quickdraw::Generators

	# Dynamic Symbols skip the name cache, so these come from a literal. There are more
	# than the cache holds, with names either side of each buffer's size.
	name_words = %w[on click href src xlink srcdoc sandbox http equiv id data aria style class title values to x]
	static_names = name_words.product(["", *name_words]).map { |a, b| b.empty? ? a : "#{a}_#{b}" }
	static_names.push("onclick", "Id", "ID", "HTTP", "Equiv", "xlink:href", "x y", "a=b", "é", "", "_x")
	static_names.concat([15, 16, 17, 63, 64, 65, 255, 256, 257, 765, 766, 767].map { |length| "n" * length })
	STATIC_KEYS = eval("[#{static_names.map { |name| ":#{name.dump}" }.join(', ')}]")

	# Every length the scanner reads differently: 4, 8 and 16 bytes at a time, with an overlapping tail.
	SCANNED_TEXT = G.integer(0..70).flat_map { |length| G.string(%w[a b " < > _ & : j é], length:) }

	GENERATED_SCALAR = G.one_of(
		SCANNED_TEXT,
		SCANNED_TEXT.map(&:to_sym),
		SCANNED_TEXT.map { |text| Phlex::SGML::SafeValue.new(text) },
		SCANNED_TEXT.map(&:b),
		AttributeGenerators::SCALAR,
		AttributeGenerators::ENCODED_TEXT,
	)

	GENERATED_KEY = G.one_of(G.one_of(*STATIC_KEYS), AttributeGenerators::KEY)
	GENERATED_TOKENS = G.array(G.one_of(GENERATED_SCALAR, G.array(GENERATED_SCALAR, length: 0..3)), length: 0..4)

	GENERATED_NESTED = G.hash_of(
		GENERATED_KEY,
		G.one_of(
			GENERATED_SCALAR,
			GENERATED_TOKENS,
			G.hash_of(GENERATED_KEY, G.one_of(GENERATED_SCALAR, G.hash_of(GENERATED_KEY, GENERATED_SCALAR, length: 0..2)), length: 0..3),
		),
		length: 0..4,
	)

	# Past the depth the extension follows.
	GENERATED_DEEP = G.tuple(G.integer(0..40), G.boolean).map do |depth, tokens|
		depth.times.reduce("v") { |inner, _| tokens ? [inner] : { a: inner } }
	end

	GENERATED_VALUE = G.one_of(GENERATED_SCALAR, GENERATED_TOKENS, GENERATED_NESTED, GENERATED_DEEP)
	GENERATED_ATTRIBUTES = G.hash_of(GENERATED_KEY, GENERATED_VALUE, length: 0..6)

	# What the extension may write without Ruby: names without unsafe characters, and
	# values without a quote or an angle bracket.
	SERIALIZED = %r(\A(?: [^\s"'<>=/&\0]+(?:="[^"<>]*")?)*\z)

	fuzz "serialises generated attributes as the Ruby implementation does", GENERATED_ATTRIBUTES do |attributes|
		assert_equal NativeAttributesTest.compare_fetch(attributes), nil
	end

	fuzz "serialises a generated attribute as the Ruby implementation does", GENERATED_KEY, GENERATED_VALUE do |k, v|
		name = Attributes.attribute_name(k)

		assert_equal NativeAttributesTest.compare(:attribute, k, name, v), nil
		assert_equal NativeAttributesTest.compare(:reference_attribute, k, name, v), nil
	end

	fuzz "only serialises safe names and escaped values without Ruby", GENERATED_ATTRIBUTES do |attributes|
		output = Phlex.__attribute_cache__.fetch(attributes) { nil }

		assert_match output, SERIALIZED if output
	end

	if defined?(::Ractor)
		test "names Symbols the same in Ractors running at once" do
			batches = NAMED_SYMBOLS.grep(/\Ax/).reverse.each_slice(4).map { |keys| Ractor.make_shareable(keys.to_h { |k| [k, "v"] }) }
			expected = batches.map { |attributes| Attributes.instance_method(:generate_attributes).bind_call(Attributes, attributes) }

			experimental = Warning[:experimental]
			Warning[:experimental] = false
			ractors = Array.new(4) do
				Ractor.new(Ractor.make_shareable(batches)) do |batches|
					batches.map { |attributes| Phlex.__attribute_cache__.fetch(attributes) { nil } }
				end
			end

			ractors.each do |ractor|
				assert_equal(ractor.respond_to?(:value) ? ractor.value : ractor.take, expected)
			end
		ensure
			Warning[:experimental] = experimental
		end
	end

	test "fetch yields when it can't serialise the attributes" do
		assert_equal Phlex.__attribute_cache__.fetch({ class: Set["a"] }) { "fallback" }, "fallback"
	end

	test "generate_attributes stays in Ruby so a fallback doesn't run the C twice" do
		assert_equal Attributes.method(:generate_attributes).owner, Attributes
	end

	test "serialises styles without falling back" do
		attributes = { style: { color: "red", z_index: 1, font_family: :sans_serif }, data: { style: ["a", "b"] } }

		assert_equal(
			Phlex.__attribute_cache__.fetch(attributes) { raise },
			Attributes.generate_attributes(attributes),
		)

		assert_equal(
			Phlex.__attribute_cache__.fetch({ style: ["color: red", "", nil, { margin: 0 }] }) { raise },
			%( style="color: red; margin: 0;"),
		)
	end

	test "matches the Ruby implementation on styles" do
		mismatches = []

		KEYS.each do |k|
			SCALARS.each do |v|
				[{ k => v }, [v], [v, "a", { k => v }, nil, {}]].each do |styles|
					mismatches << NativeAttributesTest.compare_fetch({ style: styles })
					mismatches << NativeAttributesTest.compare(:attribute, :style, "style", styles)
				end
			end
		end

		mismatches.compact!
		assert_equal mismatches.first(3), []
	end

	test "appends attributes as Ruby does, or leaves the buffer as it was" do
		rng = Random.new(Integer(ENV.fetch("PHLEX_NATIVE_SEED", 0)))
		mismatches = Array.new(Integer(ENV.fetch("PHLEX_NATIVE_ITERATIONS", 20_000))) { NativeAttributesTest.random_append(rng) }

		assert_equal mismatches.compact.first(3), []
	end

	test "appends common attributes" do
		buffer = +""
		attributes = { class: ["a", :b_c], aria: { x_y: 1 }, disabled: true, hidden: false, href: "/?a&b" }

		assert_equal Phlex::Native.append_attributes(buffer, "<a", 0, "id", :post_1, 4, "style", { z_index: 2 }, 3, "data", { a: 1.5 }, 5, nil, "é\"", 6, nil, attributes, ">"), true
		assert_equal buffer, %(<a id="post-1" style="z-index: 2;" data-a="1.5"é&quot; class="a b-c" aria-x-y="1" disabled href="/?a&b">)
	end

	test "knows the buffer is still ASCII when text that isn't is left out" do
		buffer = +"x"
		assert_equal Phlex::Native.append_attributes(buffer, "<a", 1, "href", "javascript:é", 4, "style", { "é": nil }, 6, nil, { src: "javascript:é" }, ">"), true
		assert_equal buffer.ascii_only?, true
		assert_equal buffer.hash, "x<a>".hash
	end

	test "leaves the buffer as it was when splatting equal Strings compared by identity" do
		buffer = +"x"
		attributes = {}.compare_by_identity.tap { |hash| 2.times { |value| hash["title".dup] = value } }
		assert_equal Phlex::Native.append_attributes(buffer, "<a", 6, nil, attributes, ">"), false
		assert_equal buffer, "x"
	end

	test "appends String keys that are splatted" do
		buffer = +""
		assert_equal Phlex::Native.append_attributes(buffer, "<a", 0, "id", "a", 6, nil, { "x-on:click" => "b" }, ">"), true
		assert_equal buffer, %(<a id="a" x-on:click="b">)
	end

	test "drops unsafe references when appending" do
		buffer = +""

		assert_equal Phlex::Native.append_attributes(buffer, "<a", 1, "href", "javascript:alert(1)", 2, "values", "/a;javascript:x", 3, "data", "java\tscript:x", 6, nil, { src: "javascript:x" }, ">"), true
		assert_equal buffer, "<a>"
	end

	test "leaves the buffer as it was when a value needs Ruby" do
		long = "x" * 10_000

		[Object.new, Date.new(2020, 1, 1), Phlex::SGML::SafeValue.new("x"), [Phlex::SGML::SafeValue.new("x")], StringSubclass.new("x"), "x".encode("UTF-16LE")].each do |value|
			buffer = +"é"
			assert_equal Phlex::Native.append_attributes(buffer, "<a", 0, "title", long, 0, "id", value, ">"), false
			assert_equal buffer, "é"
			assert_equal buffer.valid_encoding?, true
		end
	end

	test "leaves the buffer as it was when a splatted key repeats an attribute before it" do
		[{ id: "b" }, { "id" => "b" }, { id: nil }, { title: "b", id: "b" }].each do |attributes|
			buffer = +"x"
			assert_equal Phlex::Native.append_attributes(buffer, "<a", 0, "id", "a", 6, nil, attributes, ">"), false
			assert_equal buffer, "x"
		end
	end

	test "leaves the buffer as it was when it's also a value" do
		buffer = +"x"
		assert_equal Phlex::Native.append_attributes(buffer, "<a", 0, "id", buffer, ">"), false
		assert_equal Phlex::Native.append_attributes(buffer, "<a", 0, "class", ["a" * 10_000, buffer], ">"), false
		assert_equal Phlex::Native.append_attributes(buffer, "<a", 5, nil, buffer, ">"), false
		assert_equal buffer, "x"
	end

	test "doesn't change a String the buffer shares its contents with" do
		original = "x" * 1_000
		buffer = original.dup
		assert_equal Phlex::Native.append_attributes(buffer, "<a", 0, "id", "y", ">"), true
		assert_equal original, "x" * 1_000
		assert_equal buffer, %(#{original}<a id="y">)
	end

	test "raises when appending to a frozen buffer" do
		assert_raises(FrozenError) { Phlex::Native.append_attributes("frozen", "<a", 0, "id", "a", ">") }
	end

	# Slow, so CI runs it in its own job, with the extension built under sanitizers.
	# GC settings are process-wide, so it runs in a fork to keep other tests out of it.
	if ENV["PHLEX_NATIVE_STRESS"] == "true"
		test "matches the Ruby implementation while the GC compacts and runs constantly" do
			reader, writer = IO.pipe

			pid = fork do
				reader.close
				rng = Random.new(0)
				mismatches = []
				GC.auto_compact = true

				5_000.times do |i|
					GC.compact if i % 100 == 0
					attributes = NativeAttributesTest.random_hash(rng)
					mismatches << NativeAttributesTest.compare_fetch(attributes)
					mismatches << NativeAttributesTest.compare(:attribute, :style, "style", attributes)
					mismatches << NativeAttributesTest.random_append(rng)
				end

				GC.stress = true
				10.times { mismatches << NativeAttributesTest.random_append(rng) }
				30.times { mismatches << NativeAttributesTest.compare_fetch(NativeAttributesTest.random_hash(rng)) }
				GC.stress = false

				writer.write(Marshal.dump(mismatches.compact.first(3).map(&:inspect)))
				writer.close
				exit!(0)
			end

			writer.close
			mismatches = Marshal.load(reader.read)
			Process.wait(pid)

			assert_equal $?.exitstatus, 0
			assert_equal mismatches, []
		end
	end

	test "matches the Ruby implementation on random attributes" do
		rng = Random.new(Integer(ENV.fetch("PHLEX_NATIVE_SEED", 0)))
		mismatches = []

		Integer(ENV.fetch("PHLEX_NATIVE_ITERATIONS", 20_000)).times do
			attributes = NativeAttributesTest.random_hash(rng)
			mismatches << NativeAttributesTest.compare_fetch(attributes)

			# The compiler only calls these with names that pass validation.
			attributes.each do |k, v|
				name = Attributes.attribute_name(k)
				Attributes.validate_attribute_name(k, name)
				method_name = Attributes.reference_attribute?(name) ? :reference_attribute : :attribute
				mismatches << NativeAttributesTest.compare(method_name, k, name, v)
				mismatches << NativeAttributesTest.compare(:attribute, k, name, v)
			rescue
				next
			end
		end

		mismatches.compact!
		assert_equal mismatches.first(3), []
	end

	fuzz "matches the Ruby implementation on generated attributes", AttributeGenerators::ATTRIBUTES, cases: 1_000 do |attributes|
		mismatches = [NativeAttributesTest.compare_fetch(attributes)]

		attributes.each do |k, v|
			name = Attributes.attribute_name(k)
			Attributes.validate_attribute_name(k, name)
			mismatches << NativeAttributesTest.compare(:attribute, k, name, v)
			mismatches << NativeAttributesTest.compare(:reference_attribute, k, name, v) if Attributes.reference_attribute?(name)
		rescue Phlex::ArgumentError
			next
		end

		assert_equal mismatches.compact, []
	end

	def self.compare_escape_value(value)
		native, ruby = [Phlex::Native, Attributes].map do |implementation|
			escaped = implementation.escape_value(value)
			[escaped, escaped.encoding, escaped.valid_encoding?, escaped.class, escaped.equal?(value), escaped.frozen?]
		rescue => e
			[e.class, e.message]
		end

		[value, native, ruby] unless native == ruby
	end

	test "escapes a value as Ruby does" do
		values = SCALARS.grep(String) + ["", "x", "é", '"', "é\"", "a" * 40, "#{'a' * 40}<", "#{'é' * 40}>\"", '{"a":"<b>"}'].flat_map do |text|
			[text, text.b, text.encode("UTF-16LE"), (text.dup.force_encoding("US-ASCII")), "#{text}\xFF", StringSubclass.new(text), text.dup]
		end

		assert_equal values.filter_map { |value| NativeAttributesTest.compare_escape_value(value) }, []
	end

	fuzz "escapes generated values as Ruby does", Quickdraw::Generators.one_of(AttributeGenerators::TEXT, AttributeGenerators::ENCODED_TEXT), cases: 1_000 do |value|
		assert_equal NativeAttributesTest.compare_escape_value(value), nil
	end

	test "matches the Ruby implementation on each key and value" do
		mismatches = []

		KEYS.each do |k|
			SCALARS.each do |v|
				mismatches << NativeAttributesTest.compare_fetch({ k => v })
				mismatches << NativeAttributesTest.compare_fetch({ data: { k => v } })
				mismatches << NativeAttributesTest.compare_fetch({ k => [v, "a", [v]] })
			end
		end

		mismatches.compact!
		assert_equal mismatches.first(3), []
	end
end
