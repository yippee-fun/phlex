# frozen_string_literal: true

require "compiler_helper"

class RenderObjectTest < Quickdraw::Test
	Foreign = Struct.new(:text)

	class Integrated < Phlex::HTML
		private def __render_object__(renderable, &block)
			if Foreign === renderable
				raw safe("<b>#{renderable.text}#{capture(&block) if block}</b>")
			else
				super
			end
		end
	end

	test "an integration can render objects Phlex doesn't recognise" do
		component = Class.new(Integrated) do
			def view_template
				render Foreign.new("one")
				render(Foreign.new("two")) { " and a block" }
				render [Foreign.new("three"), "four"]
			end
		end

		assert_equal component.new.call, "<b>one</b><b>two and a block</b><b>three</b>four"
	end

	test "an integration still raises for objects it doesn't recognise" do
		object = Object.new
		component = Class.new(Integrated) do
			define_method(:view_template) { render object }
		end

		error = assert_raises(Phlex::ArgumentError) { component.new.call }
		assert_equal error.message, "You can't render a #{object.inspect}."
	end

	test "a class that's enumerable isn't rendered as a collection" do
		enumerable = Class.new do
			extend Enumerable

			def self.each = yield("item")
		end

		component = Class.new(Phlex::HTML) do
			define_method(:view_template) { render enumerable }
		end

		error = assert_raises(Phlex::ArgumentError) { component.new.call }
		assert_equal error.message, "You can't render a #{enumerable.inspect}."
	end

	test "overriding it leaves the compiler free to inline what relies on render" do
		environment = Phlex::Compiler::Environment.new(Integrated)

		assert environment.helper?(:render)
		assert environment.svg_environment
	end
end
