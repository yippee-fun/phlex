# frozen_string_literal: true

# What a compiled method appends to the buffer, before it's lowered to Ruby.
# MethodCompiler leaves these in the method's Refract tree where the output
# goes, and the Emitter replaces each run of them with one guarded append.
module Phlex::Compiler::Output
	# Text known at compile time.
	Literal = Data.define(:text)

	# A conditional choosing between literal texts whose predicate can't raise,
	# so it can't exit early.
	Conditional = Data.define(:node)

	# A Ruby expression that evaluates to the text to append, and may raise.
	Expression = Data.define(:node)

	# An attribute whose value was serialised into locals: a String's escaped
	# text, appended between the prefix and suffix, or for any other value the
	# whole text. Appended as statements, so the String needn't be copied.
	Choice = Data.define(:escaped, :text, :prefix, :suffix)

	# Serialise every attribute before appending any of them, closing the
	# opening tag if serialisation exits early.
	Guard = Data.define(:statements, :closing)

	# An opening tag's attributes, appended by one native call. When it declines,
	# having appended nothing, the prelude runs and the parts are appended.
	Attributes = Data.define(:arguments, :prelude, :parts)

	# Stands in for a statement in the method's tree until it's emitted.
	module Statement
		def start_line = nil
		def accept(visitor) = self
	end

	# Parts appended to the buffer in order.
	Append = Data.define(:parts) do
		include Statement

		def static? = parts.all? { |part| part in Literal | Conditional }
	end

	# Parts appended to a buffer read into a local, where rendering is already
	# known, as an element method appends its opening tag.
	Opening = Data.define(:parts, :buffer) do
		include Statement
	end

	# Statements whose output is followed by the closing text however they
	# exit, unless none of it can exit early, and whether the text the closing
	# text closes was static.
	Enclosed = Data.define(:body, :closing, :opened) do
		include Statement
	end

	# A value the compiler expects, compared by a guard that can't raise or
	# have effects, so it can be tested before the text around it: the text
	# the value renders as when it holds, the statements that render it when
	# it doesn't, and those that read it, which go before the text around it.
	Expected = Data.define(:guard, :text, :otherwise, :reads) do
		include Statement
	end

	# Whether the statements can only append text that's known not to raise
	# or jump, so they need no guard.
	def self.static?(node)
		case node
		in Array then node.all? { |child| static?(child) }
		in Append then node.static?
		in Enclosed then static?(node.body)
		in Refract::StatementsNode then static?(node.body)
		else false
		end
	end
end
