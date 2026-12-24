# frozen_string_literal: true

module Phlex::Compiler
	# Rewrites one method so that the element and helper calls it makes become
	# output nodes in its tree, which the Emitter then lowers to buffer appends.
	class MethodCompiler < Refract::MutationVisitor
		include Builder

		Attributes = Data.define(:hoisted, :parts)
		NO_ATTRIBUTES = Attributes.new(hoisted: [], parts: [])

		# A part of the opening tag that runs a serialiser, which can raise, and
		# the arguments that have Phlex::Native.append_attributes write it instead.
		Serialized = Data.define(:node, :native)

		# How a value is serialised, as cases tested in order: each a condition
		# and an outcome, with an outcome for when none holds. An outcome is a
		# Value, whose text goes between the attribute's name and closing quote,
		# Text, which is the attribute's whole text, or further Cases.
		Typed = Data.define(:name, :cases, :native)

		# What Phlex::Native.append_attributes calls each way of writing a value.
		NATIVE_KINDS = { attribute: 0, reference: 1, reference_list: 2, data: 3, style: 4, text: 5, splat: 6 }.freeze
		Cases = Data.define(:cases, :otherwise)
		Value = Data.define(:node)
		Text = Data.define(:node)

		TokenChoice = Data.define(:condition, :truthy, :falsy)
		TOKEN_CONDITIONS_LIMIT = 3

		UNINLINABLE_BLOCK = "it has parameters or contains a return, break, next or local assignment"
		GUARDED_BLOCK_DEPTH_LIMIT = 4
		COMPILED_HELPERS = Set[:plain, :raw, :whitespace, :doctype, :comment, :svg].freeze

		def initialize(environment, path, diagnostics: Diagnostics.new(path))
			super()
			@environment = environment
			@path = path
			@diagnostics = diagnostics
			@locals = Locals.new
			@preamble = []
			@appends = 0
			@guarded_blocks = 0
			@compiling_calls = true
			@method_locals = Set.new
			@literal_locals = {}
		end

		# Returns nil when there's nothing to compile, unless the method is being
		# recompiled, when the definition must still replace the compiled one.
		def compile(node, keep_uncompiled: false)
			tree = visit(node)
			return tree if @appends == 0 && keep_uncompiled
			return nil if @appends == 0

			Emitter.new(@locals).visit(tree)
		end

		visit Refract::ClassNode do |node|
			node
		end

		visit Refract::ModuleNode do |node|
			node
		end

		visit Refract::LambdaNode do |node|
			without_compiling_calls { super(node) }
		end

		# A modifier form guards a single statement, so once its body compiles to
		# several it has to become a block form. A `begin` body already holds
		# several, and turning `begin … end while` into `while` would change it
		# from a post-test loop to a pre-test loop.
		[Refract::IfNode, Refract::UnlessNode, Refract::WhileNode, Refract::UntilNode].each do |modifier_node|
			visit modifier_node do |node|
				appends = @appends
				result = super(node)

				if node.inline && @appends > appends && !(node.statements in Refract::StatementsNode[body: [Refract::BeginNode]])
					result.copy(inline: false)
				else
					result
				end
			end
		end

		# Compiled code is evaluated under a path of its own, so `__FILE__` must
		# keep naming the real file.
		visit Refract::SourceFileNode do |node|
			string(@path)
		end

		# Generated locals all start with `__phlex_`, so a method that already uses
		# a name like that is refused rather than risk a collision. Parameter
		# defaults run before the body, so before the state local exists, so
		# element calls in them stay as calls.
		visit Refract::DefNode do |node|
			return node unless @stack.size == 1

			@method_locals = LocalsScanner.names(node)
			@literal_locals = LiteralLocalsScanner.literals(node)

			if (reserved = (@method_locals | BareCallScanner.names(node)).find { |name| name.start_with?("__phlex_") })
				@diagnostics.refuse(node, "#{reserved} is a name the compiler reserves for locals; names starting with __phlex_ can't be used")
				return node
			end

			@definition = node
			parameters = without_compiling_calls(because: "it's in a parameter default") { visit(node.parameters) }
			body = visit(node.body)

			node.copy(
				parameters:,
				body: mapping_exceptions([*@preamble, body])
			)
		end

		visit Refract::CallNode do |node|
			if @compiling_calls
				if statement?(node) && node.receiver.nil? && (compiled = compile_call(node))
					return compiled
				end
			elsif @uncompiled_because && statement?(node) && node.receiver.nil? && compilable?(node.name)
				keep_call(node, @uncompiled_because)
			end

			super(node)
		end

		# In an override of an element, `super` that reaches the registered element
		# renders it, as a call to the element would.
		[Refract::SuperNode, Refract::ForwardingSuperNode].each do |super_node|
			visit super_node do |node|
				if @compiling_calls
					if statement?(node) && (compiled = compile_super(node))
						return compiled
					end
				elsif @uncompiled_because && statement?(node) && @definition&.name && @environment.super_element(@definition.name)
					@diagnostics.report(node, "super keeps its call because #{@uncompiled_because}")
				end

				super(node)
			end
		end

		# A block passed to a method we don't know about might be evaluated against a
		# different receiver, so the compiled body is only used when self is
		# unchanged, and the original is kept for when it isn't. Each level of
		# nesting repeats the original bodies inside it, so past a few levels the
		# calls are left alone.
		#
		# The block may outlive the method or be built before rendering starts, so
		# the compiled body reads the state afresh rather than trusting the one
		# read on entry, and the block maps its own exceptions, as the method's
		# rescue may no longer be on the stack.
		visit Refract::BlockNode do |node|
			return super(node) unless @compiling_calls
			return without_compiling_calls { super(node) } unless node.body

			if @guarded_blocks == GUARDED_BLOCK_DEPTH_LIMIT
				return mapping_block_exceptions(
					node.copy(
						parameters: without_compiling_calls(because: "it's in a parameter default") { visit(node.parameters) },
						body: without_compiling_calls(because: "it's more than #{GUARDED_BLOCK_DEPTH_LIMIT} blocks deep") { visit(node.body) }
					)
				)
			end

			if (conflict = ReparseScanner.conflict(node))
				@diagnostics.report(node, "calls in this block are left to the runtime because #{conflict}")
				return mapping_block_exceptions(without_compiling_calls { super(node) })
			end

			appends = @appends
			@guarded_blocks += 1
			compiled = visit(node.body)
			@guarded_blocks -= 1
			return mapping_block_exceptions(without_compiling_calls { super(node) }) if appends == @appends

			original = without_compiling_calls { visit(node.body) }

			node.copy(
				parameters: without_compiling_calls(because: "it's in a parameter default") { visit(node.parameters) },
				body: statements([
					mapping_exceptions([
						if_node(
							call(read(self_local), :__phlex_equal__?, Refract::SelfNode.new),
							[write(Locals::STATE, Refract::InstanceVariableReadNode.new(name: :@_state)), compiled],
							else_body: [original]
						),
					]),
				])
			)
		end

		private def mapping_block_exceptions(block)
			block.copy(body: statements([mapping_exceptions([block.body])]))
		end

		private def mapping_exceptions(body)
			begin_node(
				body,
				rescue_clause: rescue_node(
					[constant("Exception")],
					Refract::LocalVariableTargetNode.new(name: Locals::EXCEPTION, depth: nil),
					[call(constant("Kernel"), :raise, call(constant("Phlex"), :__map_exception__, read(Locals::EXCEPTION)))]
				)
			)
		end

		private def compilable?(name)
			@environment.element(name) || (COMPILED_HELPERS.include?(name) && @environment.helper?(name)) || @environment.kit_component(name)
		end

		private def statement?(node)
			Refract::StatementsNode === @stack[-2]
		end

		# Visits code whose calls must stay as they are, so only `__FILE__` is
		# rewritten. Element and helper calls found there are reported with the
		# reason, unless the code is a copy of something compiled elsewhere.
		private def without_compiling_calls(because: nil)
			compiling_calls, uncompiled_because = @compiling_calls, @uncompiled_because
			@compiling_calls = false
			@uncompiled_because = because
			yield
		ensure
			@compiling_calls, @uncompiled_because = compiling_calls, uncompiled_because
		end

		# A call lowered to output, or kept with output compiled inside its block,
		# relies on the method meaning what it did at compile time. A call kept
		# as it was, with nothing compiled inside, doesn't.
		private def compile_call(node)
			appends = @appends

			compiled = if (element = @environment.element(node.name))
				compile_element(node, element)
			elsif @environment.helper?(node.name)
				case node.name
				in :plain then compile_plain(node)
				in :raw then compile_raw(node)
				in :whitespace then compile_whitespace(node)
				in :doctype then compile_doctype(node)
				in :comment then compile_comment(node)
				in :fragment then compile_fragment(node)
				in :svg then compile_inline_svg(node)
				else nil
				end
			elsif (component = @environment.kit_component(node.name))
				compile_kit_call(node, component)
			end

			@environment.inlined << node.name if compiled && (@appends > appends || !(Refract::CallNode === compiled))
			compiled
		end

		# A kit's method renders a new component with the arguments it's given
		# and passes its block on, so it's called that way directly. The method
		# looks the component up after its arguments are evaluated, so unless
		# they're pure they're evaluated into locals first. A splat converts its
		# value as the arguments are evaluated, and a block argument as the
		# method is called, so those are only taken when that can't be seen.
		private def compile_kit_call(node, component)
			return unless @environment.helper?(:render)
			return unless node.block in nil | Refract::BlockNode | Refract::BlockArgumentNode[expression: nil]

			arguments = node.arguments&.arguments || []
			hoisted = []

			unless arguments.all? { |argument| pure?(argument) }
				return unless arguments.all? { |argument| hoistable_argument?(argument) }

				arguments = arguments.map do |argument|
					case argument
					in Refract::KeywordHashNode
						argument.copy(elements: argument.elements.map { |assoc| assoc.copy(value: hoisted_local(attribute_value(assoc), hoisted)) })
					else
						hoisted_local(argument, hoisted)
					end
				end
			end

			# Counted as compiled output, so a block it's in is only used with self unchanged.
			@appends += 1
			@environment.inlined.merge([node.name, :render])
			new_component = Refract::CallNode.new(receiver: kit_component(component), name: :new, arguments: arguments.empty? ? nil : Refract::ArgumentsNode.new(arguments:))
			statements([*hoisted, visit(call(nil, :render, new_component, block: node.block))])
		end

		# Ruby caches a constant path, but not the `const_get` calls the kit's
		# method makes, which unlike a path reach a private constant, or one with
		# the same name at the top level. The constants may change after
		# compiling, so when the path can't be read those calls are made instead.
		private def kit_component(path)
			return kit_lookup(path) unless @environment.constant_path?(path)

			# Outside the rescue, so what those calls raise has no `cause`.
			parenthesized([
				Refract::OrNode.new(
					left: begin_node(
						[constant(path.join("::"))],
						rescue_clause: rescue_node(
							[constant("NameError")],
							Refract::LocalVariableTargetNode.new(name: Locals::EXCEPTION, depth: nil),
							[
								unless_node(
									call(constant("Phlex::Compiler"), :kit_constant_error?, read(Locals::EXCEPTION), string(path.join("::"))),
									[call(constant("Kernel"), :raise, read(Locals::EXCEPTION))]
								),
							]
						)
					),
					operator: "||",
					right: kit_lookup(path)
				),
			])
		end

		# The kit's method finds its component with these calls, from the top level.
		private def kit_lookup(path)
			path.reduce(constant("Object")) do |receiver, name|
				call(receiver, :const_get, Refract::SymbolNode.new(unescaped: name.name, quoted: false))
			end
		end

		private def hoistable_argument?(argument)
			case argument
			in Refract::SplatNode | Refract::BlockArgumentNode | Refract::ForwardingArgumentsNode then false
			in Refract::KeywordHashNode then argument.elements.all? { |assoc| assoc in Refract::AssocNode[key: Refract::SymbolNode | Refract::StringNode] }
			else true
			end
		end

		private def compile_element(node, element)
			element.void ? compile_void_element(node, element.tag) : compile_standard_element(node, element.tag)
		end

		# `super` passes the method's block when it isn't given one, which a void
		# element ignores, and the method's parameters when it isn't given
		# arguments, which is only reproduced for keywords gathered into `**`.
		# Kept as a call, it stays a `super`, with anything compiled inside its
		# block.
		private def compile_super(node)
			return unless (name = @definition.name) && (element = @environment.super_element(name))

			arguments = case node
				in Refract::SuperNode then node.arguments
				in Refract::ForwardingSuperNode then super_arguments or return
			end

			block = node.block || (Refract::BlockArgumentNode.new(expression: nil) unless element.void)
			appends = @appends
			compiled = compile_element(Refract::CallNode.new(name:, arguments:, block:), element)
			@environment.inlined_super << name if @appends > appends || !(Refract::CallNode === compiled)

			case [compiled, node]
			in [Refract::CallNode, Refract::SuperNode] then node.copy(arguments: compiled.arguments, block: node.block && compiled.block)
			in [Refract::CallNode, Refract::ForwardingSuperNode] then node.copy(block: node.block && compiled.block)
			else compiled
			end
		end

		# Anonymous keywords can't be forwarded from a block, and compiled
		# content can end up in one, so they're only forwarded by a `super` in
		# the method's own statements.
		private def super_arguments
			case @definition.parameters
			in nil | Refract::ParametersNode[requireds: [], optionals: [], rest: nil, posts: [], keywords: [], keyword_rest: nil]
				Refract::ArgumentsNode.new(arguments: [])
			in Refract::ParametersNode[requireds: [], optionals: [], rest: nil, posts: [], keywords: [], keyword_rest: Refract::KeywordRestParameterNode[name:]] if name || @stack[-2].equal?(@definition.body)
				Refract::ArgumentsNode.new(arguments: [Refract::KeywordHashNode.new(elements: [Refract::AssocSplatNode.new(value: name && read(name))])])
			else
				nil
			end
		end

		# The runtime closes the element however its content exits, which the
		# enclosure reproduces. Only the method's own block is forwarded inline,
		# since another expression is evaluated, and may be nil, when the
		# element is called.
		private def compile_standard_element(node, tag)
			if Refract::BlockArgumentNode === node.block
				return compile_forwarded_element(node, tag) if node.block.expression.nil? && tag != "head"

				return compile_call_with_content(node, because: "its block is forwarded")
			end

			# A `break` returns from the element method, skipping what follows it.
			if (Refract::BlockNode === node.block) && breaks?(node.block)
				return compile_call_with_content(node, because: "its block has a break of its own")
			end

			attributes = compile_attributes(node, node.block ? ">" : "></#{tag}>")
			return compile_call_with_content(node, because: "it has positional arguments") unless attributes

			@environment.inlined << :block_given?

			opening = append(literal("<#{tag}"), *attributes.parts, literal(">"))

			statements([
				*attributes.hoisted,
				opening,
				Output::Enclosed.new(body: compile_content(node, element: true), closing: "</#{tag}>", opened: opening.static?),
				raw("</#{tag}>"),
				*(flush_after_head if tag == "head"),
			])
		end

		# An element given the method's block, as the element method does it: the
		# buffer and whether to render are read when it's called, the block is
		# only yielded if there is one, and without one the element is empty.
		private def compile_forwarded_element(node, tag)
			attributes = compile_attributes(node, ">")
			return compile_call_with_content(node, because: "it has positional arguments") unless attributes

			buffer = @locals.fresh(:buffer)
			length = @locals.fresh(:content_length)
			content = @locals.fresh(:content)
			close = -> (part) do
				case part
				in Output::Guard then part.with(closing: "></#{tag}>")
				in Output::Attributes then part.with(parts: part.parts.map(&close))
				else part
				end
			end
			empty = attributes.parts.map(&close)
			collected = attributes.parts.grep(Output::Attributes).flat_map(&:prelude)

			statements([
				*attributes.hoisted,
				write(buffer, call(read(state_local), :buffer)),
				if_node(
					call(nil, :block_given?),
					[
						if_node(
							should_render,
							[
								opening(buffer, literal("<#{tag}"), *attributes.parts, literal(">")),
								begin_node(
									[
										write(length, call(read(state_local), :output_bytesize)),
										write(content, yield_self),
										if_node(call(read(length), :==, call(read(state_local), :output_bytesize)), [value_output(read(content), read(buffer))]),
									],
									ensure_clause: ensure_node([call(read(buffer), :<<, string("</#{tag}>"))])
								),
							],
							else_body: [*collected, yield_self]
						),
					],
					else_body: [if_node(should_render, [opening(buffer, literal("<#{tag}"), *empty, literal("></#{tag}>"))], else_body: (collected unless collected.empty?))]
				),
				Refract::NilNode.new,
			])
		end

		private def yield_self
			Refract::YieldNode.new(arguments: Refract::ArgumentsNode.new(arguments: [Refract::SelfNode.new]))
		end

		private def value_output(content, buffer)
			return element_value_output(content, buffer) unless defined?(Phlex::Native)

			unless_node(call(constant("Phlex::Native"), :append_content, buffer, content), [element_value_output(content, buffer)])
		end

		# How an element method outputs its block's value.
		private def element_value_output(content, buffer)
			formatted = @locals.fresh(:formatted)

			elsif_chain(
				[call(constant("Phlex::SGML::SafeObject"), :===, content), call(read(state_local), :append, call(content, :to_s))],
				[call(constant("String"), :===, content), append_text(buffer, content)],
				[call(constant("Symbol"), :===, content), append_text(buffer, call(content, :name))],
				[call(Refract::NilNode.new, :===, content), Refract::NilNode.new],
				otherwise: if_node(write(formatted, call(nil, :format_object, content)), [append_text(buffer, read(formatted))])
			)
		end

		# `svg { |s| s.path(d: "…") }` renders a Phlex::SVG around its block. When
		# the block only calls Phlex::SVG's elements on its parameter, with
		# static attributes and literal content, nothing it runs can tell the
		# Phlex::SVG apart from text, so the whole element is serialised now.
		private def compile_inline_svg(node)
			return unless (svg = @environment.svg_environment)
			return unless node.block in Refract::BlockNode[
				parameters: Refract::BlockParametersNode[
					locals: [],
					parameters: Refract::ParametersNode[requireds: [Refract::RequiredParameterNode => parameter], optionals: [], rest: nil, posts: [], keywords: [], keyword_rest: nil, block: nil],
				],
			]

			used = Set.new
			return unless (body = svg_body(node.block.body, parameter.name, svg, used))
			return unless (attributes = compile_attributes(node, ">"))

			@environment.inlined.merge(%i[block_given? render])
			@environment.inlined_svg.merge(used).merge(Environment::SVG_DEPENDENCIES)

			statements([
				*attributes.hoisted,
				append(literal("<svg"), *attributes.parts, literal(">#{body}</svg>")),
			])
		end

		private def svg_body(body, parameter, svg, used)
			return "" if body.nil?
			return unless Refract::StatementsNode === body

			elements = body.body.map { |statement| svg_element(statement, parameter, svg, used) }
			elements.join unless elements.include?(nil)
		end

		# An element called on the block's parameter, serialised as Phlex::SVG
		# serialises it, or nil if it isn't static.
		private def svg_element(node, parameter, svg, used)
			return unless node in Refract::CallNode[receiver: Refract::LocalVariableReadNode[name: ^parameter], block: nil | Refract::BlockNode[parameters: nil]]
			return unless (element = svg.public_element(node.name)) && !element.void
			# A registered `head` flushes after closing.
			return if element.tag == "head" || Phlex::SGML::Elements::ATTRIBUTE_NORMALIZERS.key?(node.name)

			attributes = case node.arguments&.arguments
				in nil then {}
				in [Refract::KeywordHashNode => keyword_hash] then static_attributes(keyword_hash) or return
				else return
			end

			content = case node.block
				in nil | Refract::BlockNode[body: nil] then ""
				in Refract::BlockNode[body: Refract::StatementsNode[body: [Refract::StringNode | Refract::SymbolNode => text]]] then Phlex::Escape.html_escape(text.unescaped)
				in Refract::BlockNode[body:] then svg_body(body, parameter, svg, used) or return
			end

			used << node.name
			"<#{element.tag}#{Phlex::SGML::Attributes.generate_attributes(attributes)}>#{content}</#{element.tag}>"
		rescue Phlex::ArgumentError, ::ArgumentError, EncodingError
			# The runtime raises these when rendering, if it reaches the element.
			nil
		end

		private def compile_void_element(node, tag)
			return compile_call_with_content(node, because: "it's a void element given a block") if node.block

			attributes = compile_attributes(node, ">")
			return compile_call_with_content(node, because: "it has positional arguments") unless attributes

			statements([
				*attributes.hoisted,
				append(literal("<#{tag}"), *attributes.parts, literal(">")),
			])
		end

		private def flush_after_head
			[if_node(should_render, [call(nil, :flush)], inline: true)]
		end

		# Keeps the runtime call, but still compiles inside its block. Only for
		# methods that yield without changing self.
		private def compile_call_with_content(node, because: nil)
			keep_call(node, because) if because

			node.copy(
				arguments: visit(node.arguments),
				block: compile_block_unguarded(node.block)
			)
		end

		private def compile_block_unguarded(block)
			case block
			in Refract::BlockNode if block.body
				block.copy(
					parameters: without_compiling_calls(because: "it's in a parameter default") { visit(block.parameters) },
					body: visit(block.body)
				)
			else
				visit(block)
			end
		end

		private def compile_content(node, element: false)
			case node.block
			in nil
				[]
			in Refract::BlockNode[parameters: nil, body: nil]
				[]
			in Refract::BlockNode => block if element && (rewritten = without_self_parameter(block))
				compile_content(node.copy(block: rewritten), element:)
			in Refract::BlockNode => block if inlinable?(block)
				case block.body
				in Refract::StatementsNode[body:] if returns_nil?(body.last)
					[visit(block.body)]
				in Refract::StatementsNode[body: [statement]] if (content = compile_literal_content(statement))
					[content]
				in Refract::StatementsNode[body: [Refract::IntegerNode | Refract::FloatNode => number]] if element && (value = numeric(number)) && formats_objects?
					[plain(value.to_s)]
				in Refract::StatementsNode[body: [Refract::LocalVariableReadNode => variable]] if element && (expected = expected(variable) { [content_output(variable, element:)] })
					[expected]
				in Refract::StatementsNode[body: [Refract::ConstantReadNode | Refract::ConstantPathNode => constant]] if element && (expected = expected_constant(constant) { |value| [content_output(value, element:)] })
					[expected]
				in Refract::StatementsNode[body: [Refract::LocalVariableReadNode | Refract::InstanceVariableReadNode => variable]] if element
					[content_output(variable, element:)]
				in Refract::StatementsNode[body: [statement]] if pure?(statement) && element
					content = @locals.fresh(:content)
					[write(content, statement), content_output(read(content), element:)]
				in Refract::StatementsNode[body: [statement]] if pure?(statement)
					[implicit_output(statement)]
				else
					measured_content(Refract::ParenthesesNode.new(body: visit(block.body)), element:)
				end
			in Refract::BlockNode => block
				@diagnostics.report(node, "#{node.name}'s block is yielded at runtime because #{UNINLINABLE_BLOCK}")
				block = compile_block_unguarded(block)

				if element
					measured_content(call(constant("Phlex::Compiler"), :yield_component, Refract::SelfNode.new, block:), element:)
				else
					[yield_content(block)]
				end
			end
		end

		# A local only ever assigned a literal that's the same object each time
		# is expected to hold it, and so to render as the literal would. True
		# and false aren't, since either can be extended with SafeObject.
		private def expected(variable)
			return unless (node = @literal_locals[variable.name])

			value = literal_value(node)
			return unless String === value || same_as_literal?(value)

			expectation(value, variable) { yield }
		end

		# A constant is expected to hold what it held when compiling, if that's
		# a literal Ruby would make the same object of, read into a local before
		# the output around it.
		private def expected_constant(constant)
			return unless (names, root = constant_names(constant)) && (found = @environment.constant_value(names, root:))
			return unless same_as_literal?(found[0])

			local = @locals.fresh(:expected)
			expectation(found[0], read(local), [write(local, constant)]) { yield read(local) }
		end

		private def expectation(value, reader, reads = [])
			return unless (text = rendered_text(value)) && (literal = expected_literal(value))

			@appends += 1
			state_local
			Output::Expected.new(guard: call(literal, :equal?, reader), text:, otherwise: yield, reads:)
		end

		private def constant_names(node)
			case node
			in Refract::ConstantReadNode then [[node.name], false]
			in Refract::ConstantPathNode[parent: nil] then [[node.name], true]
			in Refract::ConstantPathNode[parent: Refract::ConstantReadNode | Refract::ConstantPathNode => parent]
				(names, root = constant_names(parent)) && [[*names, node.name], root]
			else nil
			end
		end

		private def literal_value(node)
			case node
			in Refract::StringNode then node.unescaped
			in Refract::SymbolNode then node.unescaped.to_sym
			in Refract::IntegerNode | Refract::FloatNode then numeric(node)
			in Refract::NilNode then nil
			in Refract::TrueNode then true
			in Refract::FalseNode then false
			end
		end

		VALUE_CLASS = Kernel.instance_method(:class)
		FROZEN = Kernel.instance_method(:frozen?)
		INTERNED = String.instance_method(:-@)
		UNFROZEN = String.instance_method(:+@)
		INTEGER_TEXT = Integer.instance_method(:to_s)
		FLOAT_TEXT = Float.instance_method(:to_s)
		FINITE = Float.instance_method(:finite?)
		ZERO = Float.instance_method(:zero?)
		PARSE_INTEGER = Kernel.instance_method(:Integer)
		PARSE_FLOAT = Kernel.instance_method(:Float)

		# Whether a literal written in the compiled code would evaluate to the
		# very same object, which is only so for a few immediates and for a
		# String that's the interned copy of its text. The guard compares with
		# the interned copy, which never has a singleton class or instance
		# variables, so this only rules out a guard that could never hold.
		# Interning a frozen String that can be makes it the interned copy. A
		# Float zero is left out, since an engine comparing Floats by value
		# would take -0.0 for 0.0. Only core methods as Ruby loaded them run.
		private def same_as_literal?(value)
			klass = VALUE_CLASS.bind_call(value)

			if klass.equal?(String)
				FROZEN.bind_call(value) && INTERNED.bind_call(value).equal?(value) && INTERNED.bind_call(UNFROZEN.bind_call(value)).equal?(value)
			elsif klass.equal?(Integer)
				PARSE_INTEGER.bind_call(self, INTEGER_TEXT.bind_call(value)).equal?(value)
			elsif klass.equal?(Float)
				FINITE.bind_call(value) && !ZERO.bind_call(value) && PARSE_FLOAT.bind_call(self, FLOAT_TEXT.bind_call(value)).equal?(value)
			else
				klass.equal?(Symbol) || klass.equal?(NilClass)
			end
		end

		private def rendered_text(value)
			case value
			in String then Phlex::Escape.html_escape(value)
			in Symbol then Phlex::Escape.html_escape(value.name)
			in nil then ""
			in Integer | Float then value.to_s if formats_objects?
			else nil
			end
		end

		private def expected_literal(value)
			case value
			in String then call(string(value), :-@)
			in Symbol then Refract::SymbolNode.new(unescaped: value.name, quoted: true)
			in Integer then Refract::IntegerNode.new(value:)
			in Float then Refract::FloatNode.new(value: value.to_s)
			in nil then Refract::NilNode.new
			end
		end

		# A FloatNode holds its literal's source, such as `1e3`.
		private def numeric(node)
			case node
			in Refract::IntegerNode then node.value
			in Refract::FloatNode then node.prism_node&.value
			end
		end

		# An element formats a number its block returns with format_object.
		private def formats_objects?
			return false unless @environment.helper?(:format_object)

			@environment.inlined << :format_object
			true
		end

		# The runtime outputs a block's value only if the block wrote nothing.
		private def measured_content(value, element:)
			length = @locals.fresh(:content_length)
			content = @locals.fresh(:content)

			[
				write(length, call(read(state_local), :output_bytesize)),
				write(content, value),
				if_node(call(read(length), :==, call(read(state_local), :output_bytesize)), [content_output(read(content), element:)]),
			]
		end

		# An element method outputs its block's value itself, while other
		# helpers call __implicit_output__.
		private def content_output(content, element:)
			if element
				@appends += 1
				if_node(should_render, [value_output(content, buffer)])
			else
				implicit_output(content)
			end
		end

		private def implicit_output(node)
			call(nil, :__implicit_output__, node)
		end

		private def yield_content(block)
			call(nil, :__yield_content__, block:)
		end

		# An element's block whose only parameter is the element's receiver, with
		# the elements called on the parameter called bare instead. A bare call
		# with no arguments would read a local of the same name, so a name the
		# method uses as a local is left alone.
		private def without_self_parameter(block)
			return unless block.body && block.parameters in Refract::BlockParametersNode[
				locals: [],
				parameters: Refract::ParametersNode[requireds: [Refract::RequiredParameterNode => parameter], optionals: [], rest: nil, posts: [], keywords: [], keyword_rest: nil, block: nil],
			]

			body = SelfParameter.rewrite(block.body, parameter.name) do |name|
				@environment.public_element(name) && !@method_locals.include?(name)
			end

			rewritten = body && block.copy(parameters: nil, body:)
			rewritten if rewritten && inlinable?(rewritten)
		end

		private def inlinable?(block)
			block.parameters.nil? && InlineScanner.inlinable?(block.body)
		end

		# Whether a statement's value is known to be nil, so the runtime's implicit
		# output of a block's return value can be skipped. The elements and
		# helpers that answer is built on are recorded as relied on, but only
		# when the answer is yes, since otherwise nothing is built on them.
		private def returns_nil?(node)
			relied = []
			known = nil_valued?(node, relied)
			@environment.inlined.merge(relied) if known
			known
		end

		private def nil_valued?(node, relied)
			case node
			in nil | Refract::NilNode
				true
			in Refract::CallNode if node.receiver.nil?
				# A `break` in its block returns from the call with its value.
				known = !((Refract::BlockNode === node.block) && breaks?(node.block)) && (
					@environment.element(node.name) ||
					(@environment.helper?(node.name) && node.name in :plain | :whitespace | :doctype | :comment | :fragment | :raw) ||
					render_returns_nil?(node)
				)
				relied << node.name if known
				known
			in Refract::IfNode
				nil_valued?(node.statements&.body&.last, relied) && nil_valued?(node.subsequent, relied)
			in Refract::UnlessNode
				nil_valued?(node.statements&.body&.last, relied) && nil_valued?(node.else_clause, relied)
			in Refract::ElseNode
				nil_valued?(node.statements&.body&.last, relied)
			in Refract::CaseNode | Refract::CaseMatchNode
				node.conditions.all? { |condition| nil_valued?(condition.statements&.body&.last, relied) } && nil_valued?(node.else_clause, relied)
			else
				false
			end
		end

		# `render` returns nil, unless a `break` in its block, or in a default for
		# one of the block's parameters, returns from it.
		private def render_returns_nil?(node)
			node.name == :render && @environment.helper?(:render) && case node.block
				in nil then true
				in Refract::BlockNode => block then !breaks?(block)
				else false
			end
		end

		# Whether a `break` in the block, or in a default for one of its
		# parameters, would return from the call it's passed to.
		private def breaks?(block)
			[block.parameters, block.body].compact.any? { |part| BreakScanner.breaks?(part) }
		end

		# An interpolation that writes to the buffer changes what the runtime does
		# with the string, so only pure interpolations are compiled. They're
		# escaped as one expression, so the whole string is built before any of
		# it is appended, as at runtime. A conditional over literals is escaped
		# branch by branch.
		private def compile_literal_content(node)
			case node
			in Refract::StringNode | Refract::SymbolNode then plain(node.unescaped)
			in Refract::InterpolatedStringNode if pure?(node) then append(expression(escaped(node)))
			in Refract::NilNode then statements([])
			in Refract::IfNode | Refract::UnlessNode
				folded = fold_conditional(node) { |leaf| literal_content(leaf) }
				append(Output::Conditional.new(folded)) if folded && pure?(folded.predicate)
			else nil
			end
		end

		private def literal_content(node)
			case node
			in Refract::StringNode | Refract::SymbolNode then string(Phlex::Escape.html_escape(node.unescaped))
			in Refract::NilNode then string("")
			else nil
			end
		end

		private def compile_attributes(node, closing)
			arguments = node.arguments&.arguments
			return NO_ATTRIBUTES if arguments.nil? || arguments.empty?
			return nil unless arguments in [Refract::KeywordHashNode => keyword_hash]

			if (static = static_attributes(keyword_hash))
				begin
					normalize_attributes(node.name, static)
					return Attributes.new(hoisted: [], parts: [literal(Phlex::SGML::Attributes.generate_attributes(static))])
				rescue => e
					# Left to the runtime to raise, in case this code is never reached.
					@diagnostics.report(node, "#{node.name}'s attributes are serialised at runtime because serialising them now raised #{e.class}: #{e.message}")
					return compile_attribute_hash(node.name, keyword_hash, closing)
				end
			end

			compile_attribute_pieces(node, keyword_hash, closing) || compile_attribute_hash(node.name, keyword_hash, closing)
		end

		# Serialises each attribute on its own when every key is a literal. Static
		# values are serialised now, and each dynamic value goes to the helper for
		# its key with the name checks already done. The runtime evaluates every
		# value before serialising any, so every value up to the last impure one
		# is hoisted, and so is every dynamic value when there's more than one,
		# since serialising one could change what another reads.
		private def compile_attribute_pieces(node, keyword_hash, closing)
			normalized_keys = Phlex::SGML::Elements::NORMALIZED_ATTRIBUTES[node.name]
			elements = keyword_hash.elements
			last_impure = elements.rindex { |assoc| !(Refract::AssocNode === assoc) || !pure?(attribute_value(assoc)) }
			several_dynamic = elements.count { |assoc| !(Refract::AssocNode === assoc) || !static_attribute_value(attribute_value(assoc)) } > 1
			keys = Set.new
			hoisted = []

			pieces = catch(:together) do
				elements.each_with_index.map do |assoc, index|
					throw :together, "a key is splatted or isn't a literal" unless assoc in Refract::AssocNode[key: Refract::StringNode | Refract::SymbolNode => key]

					key_value = static_value(key)
					value = attribute_value(assoc)
					throw :together, "#{key_value} is rewritten by the element's attribute normaliser" if normalized_keys&.include?(key_value) && !string_literal?(value)
					throw :together, "#{key_value} is repeated" unless keys.add?(key_value)

					attribute_piece(key, key_value, value, hoisted, hoist: several_dynamic || (last_impure && index <= last_impure))
				rescue Phlex::ArgumentError => e
					throw :together, "#{key_value} raised #{e.class}: #{e.message}"
				end
			end

			case pieces
			in String => reason
				@diagnostics.report(node, "#{node.name}'s attributes are serialised together because #{reason}")
				nil
			in Array
				Attributes.new(hoisted:, parts: attribute_parts(pieces.flatten(1), closing))
			end
		end

		# Normalizers only rewrite lists, so they leave these alone.
		private def string_literal?(node)
			Refract::StringNode === node || Refract::InterpolatedStringNode === node
		end

		# Shorthand `title:` wraps its value in an ImplicitNode, which the
		# formatter prints as nothing when it's taken out of the hash. A
		# shorthand named like a keyword, such as `class:`, can't be read by its
		# name anywhere else, so it's read back out of a hash of its own.
		private def attribute_value(assoc)
			case assoc.value
			in Refract::ImplicitNode => implicit if KEYWORDS.include?(implicit.value.name)
				call(Refract::HashNode.new(elements: [assoc]), :[], assoc.key)
			in Refract::ImplicitNode => implicit
				implicit.value
			else
				assoc.value
			end
		end

		KEYWORDS = %i[__ENCODING__ __LINE__ __FILE__ BEGIN END alias and begin break case class def defined? do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield].to_set.freeze

		# One attribute's parts of the opening tag.
		private def attribute_piece(key, key_value, value, hoisted, hoist:)
			if (static = static_attribute_value(value))
				return [literal(serialized_attribute(key_value, static[0]))]
			end

			name = Phlex::SGML::Attributes.attribute_name(key_value)
			Phlex::SGML::Attributes.validate_attribute_name(key_value, name)

			if (folded = fold_conditional(value) { |leaf| (static = static_attribute_value(leaf)) && string(serialized_attribute(key_value, static[0])) })
				if hoist
					# Save just the decision when both outcomes are literal, so the
					# emitter can still fuse the surrounding markup into each one.
					# Nested decisions must all be made before the next attribute.
					unless simple_conditional?(folded)
						return [expression(hoisted_local(folded, hoisted))]
					end

					folded = folded.copy(predicate: hoisted_condition(folded.predicate, hoisted))
				end

				return [Output::Conditional.new(folded)]
			end

			if (tokens = token_list(key_value, value, hoisted))
				return [Output::Conditional.new(tokens)]
			end

			reference = Phlex::SGML::Attributes.reference_attribute?(name)

			if !reference && (nested = nested_attributes(key_value, name, value, hoisted))
				return nested
			end

			# A `data` value that isn't a literal Hash may be a URL, as on `object`.
			reference ||= Phlex::SGML::Attributes.data_attribute?(name)

			# An interpolation is always a String, so it only needs its quotes
			# escaped. That can raise, as for a string that isn't ASCII-compatible,
			# or on TruffleRuby one that isn't valid, so it's done inside the guard.
			quotable = Refract::InterpolatedStringNode === value
			# A later entry of a list such as `values` can be a script URL, whatever the first is.
			safe_prefix = reference && quotable && !Phlex::SGML::Attributes.reference_list_attribute?(name) && safe_reference_prefix?(value)
			value = hoisted_local(value, hoisted) if hoist || (quotable && !reference) || safe_prefix

			if quotable && !reference
				return [literal(" #{name}=\""), Serialized.new(quoted(value), native_argument(:text, nil, value)), literal('"')]
			end

			if safe_prefix
				serialized = call(constant("Phlex::SGML::Attributes"), :reference_attribute, key, string(name), value)
				return [Typed.new(name:, cases: Cases.new(cases: [[decodable(value), Value.new(quoted(value))]], otherwise: Text.new(serialized)), native: native_argument(value_kind(key_value, name), name, value))]
			end

			if reference
				value = hoisted_local(value, hoisted) unless hoist
				return [Serialized.new(call(constant("Phlex::SGML::Attributes"), :reference_attribute, key, string(name), value), native_argument(value_kind(key_value, name), name, value))]
			end

			value = hoisted_local(value, hoisted) unless hoist
			[typed_attribute(value, name, kind: value_kind(key_value, name)) { call(constant("Phlex::SGML::Attributes"), :attribute, key, string(name), value) }]
		end

		private def simple_conditional?(node)
			alternative = (Refract::IfNode === node) ? node.subsequent : node.else_clause
			Refract::StringNode === node.statements.body.first &&
				Refract::ElseNode === alternative && Refract::StringNode === alternative.statements.body.first
		end

		# Keep the expression in condition position, where e.g. a range is a flip-flop.
		private def hoisted_condition(predicate, hoisted)
			hoisted_local(if_node(predicate, [Refract::TrueNode.new], else_body: [Refract::FalseNode.new]), hoisted)
		end

		# Whether an interpolated reference starts with text that rules out a
		# `javascript:` URL, whatever follows it. The runtime decodes character
		# references and keeps only letters and colons before checking, so the
		# text mustn't contain anything decoding could change, and what's left of
		# it must differ from `javascript:` before either ends.
		private def safe_reference_prefix?(node)
			prefix = node.parts.first
			return false unless Refract::StringNode === prefix

			text = prefix.unescaped
			return false unless text.ascii_only? && !text.include?("&") && !text.include?('"')

			normalized = text.downcase.delete("^a-z:")
			!normalized.empty? && !normalized.start_with?("javascript:") && !"javascript:".start_with?(normalized)
		end

		private def native_argument(kind, name, value)
			[Refract::IntegerNode.new(value: NATIVE_KINDS.fetch(kind)), name ? string(name) : Refract::NilNode.new, value]
		end

		private def value_kind(key, name)
			if key == :style then :style
			elsif Phlex::SGML::Attributes.data_attribute?(name) then :data
			elsif Phlex::SGML::Attributes.reference_list_attribute?(name) then :reference_list
			elsif Phlex::SGML::Attributes.reference_attribute?(name) then :reference
			else :attribute
			end
		end

		# Whether decoding the string's character references can't raise.
		private def decodable(node)
			Refract::OrNode.new(
				left: call(node, :ascii_only?),
				operator: "||",
				right: Refract::AndNode.new(left: call(constant("Encoding::UTF_8"), :equal?, call(node, :encoding)), operator: "&&", right: call(node, :valid_encoding?))
			)
		end

		# A String only needs its quotes escaped, a Symbol its name too with
		# underscores as dashes, and a number is written as it is. Anything else
		# is serialised as the serialiser does, without calling it for true, nil
		# or false, which come first as they do there. The value is read more
		# than once, so it must be a local of the compiler's, which a String's
		# methods can't reassign.
		private def typed_attribute(value, name, kind: :attribute)
			number = Refract::OrNode.new(left: call(constant("Integer"), :===, value), operator: "||", right: call(constant("Float"), :===, value))

			truthy = Cases.new(
				cases: [
					[call(constant("Symbol"), :===, value), Value.new(call(constant("Phlex::Compiler"), :symbol_value, value))],
					[number, Value.new(call(value, :to_s))],
				],
				otherwise: Text.new(yield)
			)

			cases = Cases.new(
				cases: [
					[call(constant("String"), :===, value), Value.new(quoted(value))],
					[call(Refract::TrueNode.new, :===, value), Text.new(string(" #{name}"))],
					[value, truthy],
				],
				otherwise: Text.new(string(""))
			)

			Typed.new(name:, cases:, native: native_argument(kind, name, value))
		end

		# Writes the value's text in the guard, to be appended as it is, which is
		# only safe for the last value serialised: a later serialiser could change
		# a String in place.
		private def choice(typed)
			escaped = @locals.fresh(:escaped)
			text = @locals.fresh(:text)

			statement = lower_cases(typed.cases) do |outcome|
				case outcome
				in Value[node] then [write(escaped, node)]
				in Text[node] then [write(text, node), write(escaped, Refract::NilNode.new)]
				end
			end

			[statement, Output::Choice.new(escaped:, text:, prefix: " #{typed.name}=\"", suffix: '"')]
		end

		# Builds the attribute's text in the guard, as the serialiser builds it.
		private def built(typed)
			lower_cases(typed.cases) do |outcome|
				case outcome
				in Value[node] then call(call(call(string(" #{typed.name}=\""), :+@), :<<, node), :<<, string('"'))
				in Text[node] then node
				end
			end
		end

		private def lower_cases(outcome, &)
			case outcome
			in Cases[cases:, otherwise:]
				elsif_chain(*cases.map { |condition, nested| [condition, lower_cases(nested, &)] }, otherwise: lower_cases(otherwise, &))
			else
				yield outcome
			end
		end

		# A hash of nested attributes with literal keys, such as `data:`, is
		# serialised entry by entry. Static entries are serialised now, and each
		# dynamic value is evaluated into a local where the hash is, then
		# serialised in order. A `style:` hash is serialised as styles, so it's
		# left to the serialiser. A literal hash inside one is serialised the same
		# way, with its entry's name as its base, as the serialiser recurses.
		private def nested_attributes(key_value, name, value, hoisted)
			nested_entries(name, value, hoisted) unless key_value == :style
		end

		private def nested_entries(name, value, hoisted)
			return unless Refract::HashNode === value

			base = "#{name}-"
			return unless value.elements.all? { |assoc| assoc in Refract::AssocNode[key: Refract::StringNode | Refract::SymbolNode] }

			entries = value.elements.map { |assoc| [static_value(assoc.key), assoc.key, attribute_value(assoc)] }
			return unless entries.map(&:first).uniq.length == entries.length

			begin
				entries = entries.map do |(nested_key_value, nested_key, nested_value)|
					nested_name = Phlex::Compiler.nested_attributes(nested_key_value, true, base).delete_prefix(" ")

					if (static = static_attribute_value(nested_value))
						[:static, Phlex::Compiler.nested_attributes(nested_key_value, static[0], base)]
					else
						[:dynamic, nested_key, nested_name, nested_value]
					end
				end
			rescue
				# Left to the serialiser, which skips a key whose value is nil or false.
				return
			end

			entries.flat_map do |entry|
				case entry
				in [:static, text]
					[literal(text)]
				in [:dynamic, nested_key, nested_name, nested_value]
					nested_entries(nested_name, nested_value, hoisted) || begin
						nested_value = hoisted_local(nested_value, hoisted)
						[typed_attribute(nested_value, nested_name) { call(constant("Phlex::Compiler"), :nested_attributes, nested_key, nested_value, string(base)) }]
					end
				end
			end
		end

		# Each body is a node, or an array of statements.
		private def elsif_chain(*branches, otherwise:)
			branches.reverse.reduce(Refract::ElseNode.new(statements: statements(Array(otherwise)))) do |subsequent, (predicate, body)|
				Refract::IfNode.new(inline: false, predicate:, statements: statements(Array(body)), subsequent:)
			end
		end

		# A list of literal tokens, some chosen by conditions, is serialised now
		# for every combination of the conditions. Each condition is tested once,
		# in order, where the runtime evaluates it, and stays in condition
		# position, where some expressions mean something else. Only ASCII text is
		# chosen this way, since appending it can't fail whatever the buffer holds.
		private def token_list(key_value, value, hoisted)
			return unless Refract::ArrayNode === value

			tokens = catch(:dynamic) { value.elements.map { |element| token_choice(element) } }
			choices = tokens&.grep(TokenChoice)
			return unless choices&.length&.between?(1, TOKEN_CONDITIONS_LIMIT)

			texts = token_texts(key_value, tokens, choices.length)
			return unless texts

			conditions = choices.map { |choice| hoisted_condition(choice.condition, hoisted) }

			token_tree(conditions, texts)
		end

		# The serialised text for each combination of the conditions.
		private def token_texts(key_value, tokens, conditions)
			texts = [true, false].repeated_permutation(conditions).to_h do |picks|
				pick = picks.each
				chosen = tokens.map { |token| (TokenChoice === token) ? (pick.next ? token.truthy : token.falsy) : token }
				[picks, serialized_attribute(key_value, chosen)]
			end

			texts if texts.each_value.all?(&:ascii_only?)
		rescue
			nil
		end

		private def token_tree(conditions, texts, picks = [])
			return string(texts.fetch(picks)) if picks.length == conditions.length

			if_node(conditions[picks.length], [token_tree(conditions, texts, [*picks, true])], else_body: [token_tree(conditions, texts, [*picks, false])])
		end

		# A literal token, or a condition choosing between two.
		private def token_choice(node)
			case node
			in Refract::ParenthesesNode[body: Refract::StatementsNode[body: [inner]]] then token_choice(inner)
			in Refract::IfNode[subsequent: nil | Refract::ElseNode]
				TokenChoice.new(condition: node.predicate, truthy: branch_token(node.statements), falsy: branch_token(node.subsequent&.statements))
			in Refract::UnlessNode
				TokenChoice.new(condition: node.predicate, truthy: branch_token(node.else_clause&.statements), falsy: branch_token(node.statements))
			# `x && "token"` is the token or a falsy `x`, which is nil or false,
			# and the serialiser skips both.
			in Refract::AndNode if same_as_condition?(node.left)
				TokenChoice.new(condition: node.left, truthy: token_literal(node.right), falsy: nil)
			else
				token_literal(node)
			end
		end

		# Whether an expression means the same in condition position, where a
		# regular expression literal matches `$_` and a range is a flip-flop.
		private def same_as_condition?(node)
			case node
			in Refract::CallNode[name: :!, receiver:, arguments: nil] then receiver.nil? || same_as_condition?(receiver)
			in Refract::CallNode | Refract::LocalVariableReadNode | Refract::ItLocalVariableReadNode | Refract::InstanceVariableReadNode |
				Refract::ConstantReadNode | Refract::ConstantPathNode | Refract::GlobalVariableReadNode | Refract::ClassVariableReadNode
				true
			in Refract::ParenthesesNode[body: Refract::StatementsNode[body: [inner]]] then same_as_condition?(inner)
			in Refract::AndNode | Refract::OrNode then same_as_condition?(node.left) && same_as_condition?(node.right)
			else false
			end
		end

		private def branch_token(branch)
			case branch
			in nil then nil
			in Refract::StatementsNode[body: [statement]] then token_literal(statement)
			else throw :dynamic
			end
		end

		private def token_literal(node)
			case node
			in Refract::StringNode | Refract::SymbolNode | Refract::IntegerNode | Refract::FloatNode | Refract::NilNode | Refract::FalseNode then static_value(node)
			in Refract::ArrayNode then node.elements.map { |element| token_literal(element) }
			else throw :dynamic
			end
		end

		# The runtime only copies the string if it has characters to escape, and
		# checks for them as this does.
		private def quoted(node)
			# The C extension finds there's nothing to escape faster than Ruby can ask.
			return call(constant("Phlex::Native"), :escape_value, node) if defined?(Phlex::Native)

			escapable = Refract::OrNode.new(
				left: Refract::OrNode.new(left: call(node, :include?, string('"')), operator: "||", right: call(node, :include?, string("<"))),
				operator: "||",
				right: call(node, :include?, string(">"))
			)

			parenthesized([
				if_node(escapable, [call(constant("Phlex::Compiler"), :escape_value, node)], else_body: [node]),
			])
		end

		private def hoisted_local(node, hoisted)
			local = @locals.fresh(:value)
			hoisted << write(local, visit(node))
			read(local)
		end

		private def serialized_attribute(key, value)
			Phlex::SGML::Attributes.generate_attributes({ key => value })
		end

		# The runtime builds the whole attribute string before appending any of
		# it, so if a value is invalid the tag closes empty. Serialisations are
		# all evaluated into locals in the first part, and appended after.
		private def attribute_parts(parts, closing)
			writes = []

			arguments = parts.flat_map do |part|
				case part
				in Serialized | Typed then part.native
				in Output::Literal then [part]
				in Output::Conditional | Output::Expression then [part.node]
				end
			end

			last = parts.rindex { |part| part in Serialized | Typed }

			parts = parts.each_with_index.map do |part, index|
				part = Serialized.new(built(part), part.native) if Typed === part && index != last

				case part
				in Serialized[node:]
					local = @locals.fresh(:attribute)
					writes << write(local, node)
					expression(read(local))
				in Typed
					statement, choice = choice(part)
					writes << statement
					choice
				else
					part
				end
			end

			return parts if writes.empty?

			parts.unshift(Output::Guard.new(statements: writes, closing:))
			return parts unless defined?(Phlex::Native)

			[Output::Attributes.new(arguments:, prelude: [], parts:)]
		end

		# Whether splatting nil into a Hash literal is allowed, as it is in a call.
		# After another pair, a splat then builds the same Hash in either, but YJIT
		# doesn't compile a call that splats. A splat that comes first can keep the
		# splatted Hash's class and default.
		SPLATS_IN_LITERALS = RUBY_ENGINE == "ruby" && RUBY_VERSION.to_f >= 4.0

		private def compile_attribute_hash(element, keyword_hash, closing)
			compile_splatted_attributes(element, keyword_hash, closing) || attribute_hash(element, keyword_hash, closing)
		end

		# Literal keys followed by one splat are written natively without building
		# their Hash, unless a splatted key repeats one of them. Each value is
		# evaluated once, in order, into a local either way.
		private def compile_splatted_attributes(element, keyword_hash, closing)
			return unless defined?(Phlex::Native) && SPLATS_IN_LITERALS && !attribute_normalizer(element)
			return unless keyword_hash.elements in [Refract::AssocNode, *, Refract::AssocSplatNode[value: Refract::Node => splat]]

			pairs = keyword_hash.elements[0..-2]
			return unless pairs.all? { |pair| pair in Refract::AssocNode[key: Refract::SymbolNode] }

			keys = pairs.map { |pair| static_value(pair.key) }
			return if keys.uniq!

			names = keys.map do |key|
				Phlex::SGML::Attributes.attribute_name(key).tap { |name| Phlex::SGML::Attributes.validate_attribute_name(key, name) }
			end

			hoisted = []
			arguments = []
			elements = pairs.zip(keys, names).map do |pair, key, name|
				value = hoisted_local(attribute_value(pair), hoisted)
				arguments.concat(native_argument(value_kind(key, name), name, value))
				Refract::AssocNode.new(key: pair.key, value:)
			end

			splatted = hoisted_local(splat, hoisted)
			arguments.concat(native_argument(:splat, nil, splatted))

			hash = attribute_hash(element, Refract::KeywordHashNode.new(elements: [*elements, Refract::AssocSplatNode.new(value: splatted)]), closing)
			Attributes.new(hoisted:, parts: [Output::Attributes.new(arguments:, prelude: hash.hoisted, parts: hash.parts)])
		rescue Phlex::ArgumentError
			# Left to the serialiser, which skips a key whose value is nil or false.
			nil
		end

		private def attribute_hash(element, keyword_hash, closing)
			hash = case keyword_hash.elements
				in [Refract::AssocNode, *] if SPLATS_IN_LITERALS then Refract::HashNode.new(elements: keyword_hash.elements)
				in [*, Refract::AssocSplatNode, *] then call(constant("Phlex::Compiler"), :keywords, keyword_hash)
				else Refract::HashNode.new(elements: keyword_hash.elements)
			end
			hoisted = []
			hash = hoisted_local(hash, hoisted)
			attributes = @locals.fresh(:attributes)

			# Element methods only serialise a hash that has something in it.
			serialized = if_node(
				call(call(hash, :length), :>, Refract::IntegerNode.new(value: 0)),
				[*normalize_call(element, hash), cached_attributes(hash)],
				else_body: [string("")]
			)

			Attributes.new(
				hoisted:,
				parts: [
					Output::Guard.new(statements: [write(attributes, serialized)], closing:),
					expression(read(attributes)),
				]
			)
		end

		# As the element method serialises them, through the attribute cache.
		private def cached_attributes(hash)
			call(
				call(read(state_local), :attribute_cache),
				:fetch,
				hash,
				block: Refract::BlockNode.new(parameters: nil, body: statements([call(constant("Phlex::SGML::Attributes"), :generate_attributes, hash)]))
			)
		end

		# Normalizers rewrite the hash in place.
		private def normalize_call(element, hash)
			if (normalizer = attribute_normalizer(element))
				[call(constant("Phlex::SGML::Elements"), normalizer, hash)]
			else
				[]
			end
		end

		private def normalize_attributes(element, attributes)
			if (normalizer = attribute_normalizer(element))
				Phlex::SGML::Elements.public_send(normalizer, attributes)
			end
		end

		private def attribute_normalizer(element)
			Phlex::SGML::Elements::ATTRIBUTE_NORMALIZERS[element]
		end

		private def static_attributes(keyword_hash)
			catch(:dynamic) { static_hash(keyword_hash.elements) }
		end

		# The value wrapped in an array, since a static value can be nil.
		private def static_attribute_value(node)
			catch(:dynamic) { [static_value(node)] }
		end

		private def static_hash(elements)
			elements.to_h do |element|
				throw :dynamic unless Refract::AssocNode === element
				throw :dynamic unless element.key in Refract::StringNode | Refract::SymbolNode
				[static_value(element.key), static_value(element.value)]
			end
		end

		private def static_value(node)
			case node
			in Refract::StringNode then node.unescaped
			in Refract::SymbolNode then node.unescaped.to_sym
			in Refract::IntegerNode | Refract::FloatNode then numeric(node) || throw(:dynamic)
			in Refract::TrueNode then true
			in Refract::FalseNode then false
			in Refract::NilNode then nil
			in Refract::ArrayNode then node.elements.map { |element| static_value(element) }
			in Refract::HashNode then static_hash(node.elements)
			in Refract::CallNode if set_literal?(node) then Set.new(node.arguments.arguments.map { |element| static_value(element) })
			else throw :dynamic
			end
		end

		private def set_literal?(node)
			node.name == :[] && node.block.nil? && node.arguments && (
				(Refract::ConstantReadNode === node.receiver && node.receiver.name == :Set && @environment.standard_set?) ||
				(Refract::ConstantPathNode === node.receiver && node.receiver.parent.nil? && node.receiver.name == :Set)
			)
		end

		# Rebuilds a conditional with each literal branch replaced by the block's
		# result, or returns nil if a branch isn't a literal the block handles or
		# a nested condition isn't pure. The outermost condition is left for the
		# caller to check, since the whole conditional can be hoisted. A branch
		# that's missing evaluates to nil, so it gets a nil leaf, which is why a
		# modifier form becomes a block form.
		private def fold_conditional(node, &leaf)
			case node
			in Refract::IfNode | Refract::UnlessNode then catch(:dynamic) { fold(node, &leaf) }
			in Refract::ParenthesesNode[body: Refract::StatementsNode[body: [inner]]] then fold_conditional(inner, &leaf)
			else nil
			end
		end

		private def fold(node, &leaf)
			case node
			in Refract::IfNode
				node.copy(inline: false, statements: fold_branch(node.statements, &leaf), subsequent: fold_else(node.subsequent, &leaf))
			in Refract::UnlessNode
				node.copy(inline: false, statements: fold_branch(node.statements, &leaf), else_clause: fold_else(node.else_clause, &leaf))
			in Refract::ElseNode
				node.copy(statements: fold_branch(node.statements, &leaf))
			in Refract::ParenthesesNode[body: Refract::StatementsNode[body: [inner]]]
				node.copy(body: statements([fold_nested(inner, &leaf)]))
			else
				leaf.call(node) || throw(:dynamic)
			end
		end

		private def fold_nested(node, &leaf)
			throw :dynamic if node in Refract::IfNode | Refract::UnlessNode and !pure?(node.predicate)

			fold(node, &leaf)
		end

		private def fold_branch(branch, &leaf)
			case branch
			in nil then statements([fold(Refract::NilNode.new, &leaf)])
			in Refract::StatementsNode[body: [statement]] then statements([fold_nested(statement, &leaf)])
			else throw :dynamic
			end
		end

		private def fold_else(node, &leaf)
			node ? fold_nested(node, &leaf) : Refract::ElseNode.new(statements: fold_branch(nil, &leaf))
		end

		# Whether evaluating the node can't have side effects or raise, so it's
		# safe to evaluate it inside an append that may be skipped. Constants are
		# excluded: reading one can autoload or raise NameError. So are
		# interpolations and splats, which call to_s and to_hash, and hash keys
		# that could have a `hash` method of their own. Conditionals over pure
		# operands are pure, since they only choose between them.
		private def pure?(node)
			case node
			in nil | Refract::StringNode | Refract::SymbolNode | Refract::IntegerNode | Refract::FloatNode |
				Refract::RationalNode | Refract::ImaginaryNode | Refract::RegularExpressionNode |
				Refract::TrueNode | Refract::FalseNode | Refract::NilNode | Refract::SelfNode |
				Refract::LocalVariableReadNode | Refract::InstanceVariableReadNode | Refract::EmbeddedVariableNode
				true
			in Refract::ArrayNode | Refract::HashNode | Refract::KeywordHashNode then node.elements.all? { |element| pure?(element) }
			in Refract::AssocNode[key: Refract::StringNode | Refract::SymbolNode | Refract::IntegerNode | Refract::FloatNode | Refract::NilNode | Refract::TrueNode | Refract::FalseNode] then pure?(node.value)
			in Refract::InterpolatedStringNode then node.parts.all? { |part| Refract::StringNode === part }
			in Refract::ParenthesesNode then pure?(node.body)
			in Refract::StatementsNode then node.body.all? { |statement| pure?(statement) }
			in Refract::IfNode then pure?(node.predicate) && pure?(node.statements) && pure?(node.subsequent)
			in Refract::UnlessNode then pure?(node.predicate) && pure?(node.statements) && pure?(node.else_clause)
			in Refract::ElseNode then pure?(node.statements)
			in Refract::AndNode | Refract::OrNode then pure?(node.left) && pure?(node.right)
			else false
			end
		end

		# An interpolation is built, calling to_s on its parts, before the runtime
		# checks whether it's rendering, so it's evaluated into a local first.
		private def compile_plain(node)
			# Keep runtime block rejection and evaluation of forwarded block expressions.
			return keep_call(node, "it has a block") if node.block
			return keep_call(node, "__text__ is overridden") unless @environment.helper?(:__text__)

			compiled = case node.arguments&.arguments
				in [Refract::StringNode | Refract::SymbolNode => text] then plain(text.unescaped)
				in [Refract::InterpolatedStringNode => interpolated]
					text = @locals.fresh(:text)
					statements([write(text, visit(interpolated)), append(expression(escaped(read(text))))])
				in [Refract::NilNode] then Refract::NilNode.new
				in [Refract::IntegerNode | Refract::FloatNode => number] if (value = numeric(number)) && formats_objects? then plain(value.to_s)
				in [Refract::LocalVariableReadNode => variable] if (expected = expected(variable) { [node] }) then expected
				in [Refract::ConstantReadNode | Refract::ConstantPathNode => constant] if (expected = expected_constant(constant) { |value| [node.copy(arguments: node.arguments.copy(arguments: [value]))] })
					expected
				else return keep_call(node, "its argument isn't a literal or an interpolation")
			end

			@environment.inlined.merge(%i[__text__ block_given?])
			compiled
		end

		# `raw safe("…")` is a literal that skips escaping.
		private def compile_raw(node)
			# Keep evaluation of forwarded block expressions, which may raise.
			return keep_call(node, "it has a block") if node.block

			case node.arguments&.arguments
			in [Refract::CallNode[receiver: nil, name: :safe, block: nil, arguments: Refract::ArgumentsNode[arguments: [Refract::StringNode => text]]]] if @environment.helper?(:safe)
				@environment.inlined << :safe
				raw(text.unescaped)
			else
				keep_call(node, "its argument isn't safe with a string literal")
			end
		end

		private def compile_whitespace(node)
			return keep_call(node, "it has arguments") if node.arguments

			if node.block.nil?
				@environment.inlined << :block_given?
				return raw(" ")
			end

			compile_wrapped_content(node, " ", " ")
		end

		private def compile_comment(node)
			return keep_call(node, "it has arguments") if node.arguments

			compile_wrapped_content(node, "<!-- ", " -->")
		end

		# Unlike an element, the runtime has no `ensure`, so a jump out of the
		# block skips the closing text, and only a block that can be inlined is
		# compiled. A forwarded block, which may be nil, keeps the runtime call too.
		# The runtime yields with __yield_content__, so its content is only
		# inlined while that's Phlex's.
		private def compile_wrapped_content(node, opening, closing)
			unless @environment.helper?(:__yield_content__) && @environment.helper?(:__implicit_output__)
				# The block may be yielded with another `self`, so calls in it are compiled behind a check.
				return keep_call(node, "__yield_content__ or __implicit_output__ is overridden")
			end

			return compile_call_with_content(node, because: "its block is forwarded or #{UNINLINABLE_BLOCK}") unless inlinable_content?(node.block)

			@environment.inlined.merge(%i[__yield_content__ __implicit_output__ block_given?])
			statements([raw(opening), *compile_content(node), raw(closing)])
		end

		private def inlinable_content?(block)
			case block
			in nil | Refract::BlockNode[parameters: nil, body: nil] then true
			in Refract::BlockNode then inlinable?(block)
			else false
			end
		end

		private def compile_doctype(node)
			return keep_call(node, "it has arguments or a block") if node.arguments || node.block

			raw("<!doctype html>")
		end

		# A fragment always keeps its call, since it drives the render check, but
		# the content is still compiled.
		private def compile_fragment(node)
			return keep_call(node, "its block has parameters or is forwarded") unless node.block in Refract::BlockNode[parameters: nil]

			compile_call_with_content(node)
		end

		private def keep_call(node, because)
			@diagnostics.report(node, "#{node.name} keeps its call because #{because}")
			nil
		end

		private def append_text(buffer, text)
			return call(constant("Phlex::Native"), :append_text, buffer, text) if defined?(Phlex::Native)

			call(buffer, :<<, escaped(text))
		end

		private def escaped(node)
			call(constant("Phlex::Escape"), :html_escape, node)
		end

		private def plain(text)
			raw(Phlex::Escape.html_escape(text))
		end

		private def raw(text)
			append(literal(text))
		end

		private def literal(text)
			text => String

			Output::Literal.new(text)
		end

		private def expression(node)
			Output::Expression.new(node)
		end

		private def append(*parts)
			@appends += 1
			state_local

			Output::Append.new(parts:)
		end

		private def opening(buffer, *parts)
			@appends += 1
			state_local

			Output::Opening.new(parts:, buffer:)
		end

		# Guarded blocks read the state themselves, so only output outside them
		# needs it read on entry.
		private def state_local
			unless @state_local_set || @guarded_blocks > 0
				@preamble << write(Locals::STATE, Refract::InstanceVariableReadNode.new(name: :@_state))
				@state_local_set = true
			end

			Locals::STATE
		end

		private def self_local
			unless @self_local_set
				@preamble << write(Locals::SELF, Refract::SelfNode.new)
				@self_local_set = true
			end

			Locals::SELF
		end
	end
end
