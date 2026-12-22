# frozen_string_literal: true

return unless defined?(Phlex::Native)

require "attribute_generators"

class NativeTextTest < Quickdraw::Test
	def self.outcome
		result = yield
		[result.b, result.encoding, result.ascii_only?, result.valid_encoding?]
	rescue => e
		[e.class, e.message]
	end

	def self.compare(text, prefix = "prefix")
		expected = outcome { prefix.dup << Phlex::Escape.html_escape(text) }
		actual = outcome { Phlex::Native.append_text(prefix.dup, text) }
		[text, prefix, expected, actual] unless actual == expected
	end

	test "escapes the same bytes as ERB at every position across vector boundaries" do
		[1, 3, 7, 15, 16, 17, 31, 32, 33, 65].each do |length|
			length.times do |position|
				%("&'<>).each_char do |char|
					text = "a" * length
					text[position] = char
					assert_equal NativeTextTest.compare(text), nil
				end
			end
		end
	end

	test "handles long strings, dense escapes, invalid bytes and different encodings" do
		texts = [
			"",
			(0..255).to_a.pack("C*").force_encoding("UTF-8"),
			'"' * 1024,
			"é<&'😀>" * 500,
			"#{'a' * 4095}&",
			"a&b".b,
			"é<".encode("ISO-8859-1"),
			:<,
			:<.name,
			42,
			42.to_s,
		]

		["", "é", "\xFF", "x".b, "あ".encode("UTF-16LE")].each do |prefix|
			assert_equal texts.filter_map { |text| NativeTextTest.compare(text, prefix) }, []
		end
	end

	test "raises when the buffer is frozen" do
		assert_raises(FrozenError) { Phlex::Native.append_text("frozen", "<b>") }
	end

	test "respects a buffer's own append method" do
		buffer = +""
		def buffer.<<(value) = super("[#{value}]")

		assert_equal Phlex::Native.append_text(buffer, "a&b"), "[a&amp;b]"
	end

	test "can append a buffer to itself" do
		["plain", "<b>é</b>", "a&b" * 500].each do |text|
			buffer = text.dup
			Phlex::Native.append_text(buffer, buffer)
			assert_equal buffer, text + Phlex::Escape.html_escape(text)
		end
	end

	fuzz "appends generated text as ERB does", Quickdraw::Generators.one_of(AttributeGenerators::TEXT, AttributeGenerators::ENCODED_TEXT), cases: 1_000 do |text|
		assert_equal NativeTextTest.compare(text), nil
	end
end
