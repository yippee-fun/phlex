# frozen_string_literal: true

require "prism"
require "refract"

# Rewrites component methods ahead of time so that element calls become direct
# buffer appends. Compilation is safe to skip: an uncompiled component
# renders exactly the same, just slower.
#
# Each class compiles on its first render unless it, or its nearest ancestor
# that says, says `compile false`; `Phlex::Compiler.disable!` stops all of it.
# Use `Phlex::Compiler.compile(component)` to compile a class whatever it says.
# `Phlex::Compiler.precompile(component)` compiles a class the way its first
# render would, before forking or starting Ractors, and
# `Phlex::Compiler.forget(component)` drops what that recorded once a code
# reloader has unloaded it.
# `Phlex::Compiler.explain(component)` lists what's left to the runtime and why.
#
# A component's live methods say which files and lines define them. Each file
# is parsed with Prism and converted to a Refract tree, and FileCompiler
# compiles the definitions at those lines, after reopening the class and
# module statements around them with a probe so Ruby confirms which class they
# name. MethodCompiler decides what each call means, using an Environment built
# once per class body, and leaves Output nodes in the tree where text is
# appended. The Emitter then lowers those to guarded buffer appends. The
# compiled definitions are evaluated inside the original nesting under a path
# of their own, and exceptions are mapped back to the real file.
#
# The compiler is meant to be invisible: a compiled component renders exactly
# what it would have uncompiled, and code that can't be compiled faithfully is
# refused with a Phlex::Compiler::Error naming the file and line rather than
# compiled approximately. Refused: a method marked `ruby2_keywords`, a `using`
# that applies to only part of its file, two definitions of a method on one
# line, a local or bare call named like a local the compiler generates
# (`__phlex_…`), a file edited since it was loaded, a refinement in the file
# of a method compiled code calls for the runtime, such as String#include?,
# or such a core method redefined in Ruby, and redefining an inlined element
# or helper on a single instance with `extend` or a singleton method.
# Redefining one on a class or by including a module recompiles whatever
# inlined it.
#
# Nine differences remain, all deliberate:
# - Changing what an inlined element or helper resolves to through a module
#   already mixed into a compiled component, or into Phlex::SVG for an inlined
#   svg block, isn't seen: defining, removing or undefining it on that module,
#   changing its visibility there, or mixing another module into it. Nor is
#   changing the visibility of a method where it's defined, such as `new` on
#   Phlex::SGML. Call `Phlex::Compiler.recompile` on each class whose methods
#   inlined it. A method already running when one is redefined finishes as
#   compiled.
# - Attributes with literal keys are serialised without the attribute cache, so
#   a value's `to_s`, `to_h` or `iso8601` runs on every render rather than once
#   per distinct set of attributes, and its `hash` isn't called.
# - Compiled code appends the text of neighbouring elements together and reads
#   the state once per method. When an append itself fails, because the buffer
#   is frozen or holds text in an encoding the new text can't join, the partial
#   output, the exception raised and its `cause` can differ from element
#   methods appending one by one. A buffer switched mid-element, by a Fiber
#   suspended inside `capture`, and a method that started before rendering,
#   can see a different buffer, and the buffer itself passed as an attribute
#   value is read after the attribute's name is appended to it. Whether to
#   render is checked at each append, where an element method checks once,
#   which only matters to code starting a fragment mid-element. A State
#   subclass overriding its methods sees them called a different number of
#   times, and an inlined svg block skips the State and core methods the
#   runtime calls to render its Phlex::SVG, such as `around_render` and
#   `Thread#[]=`.
# - Static text and attributes are escaped and serialised once, when
#   compiling, outside `Regexp.timeout`, and so are references whose prefix
#   is known. A core method compiled code calls that's redefined after
#   compiling isn't noticed. A String subclass whose `gsub` returns something
#   other than a String, which the serialiser's own paths treat differently,
#   renders as its path for names it's seen before does.
# - A compiled method runs from generated source, under a path of its own,
#   and that's what tools see: Method#source_location, `caller`,
#   `caller_locations` and `binding.source_location` name it, and so do line
#   coverage, line breakpoints and TracePoint. An exception's `backtrace` is
#   mapped back to the real file as it leaves a compiled method, but not its
#   `backtrace_locations`, which Rails's error page reads, nor the backtrace a
#   `rescue` in the same method sees. Mapping rescues and raises it again in
#   each compiled method it leaves, so a `:raise` TracePoint sees it each
#   time. `local_variables` and `binding` in a compiled method also see the
#   compiler's `__phlex_` locals.
# - A block passed to a method the compiler doesn't know is compiled alongside
#   a copy of the original, used when the block runs with another `self`. A
#   literal Ruby reuses on each evaluation, such as a regular expression or a
#   range, is a different object in each copy.
# - Compiling, recompiling or decompiling a class defines its methods again,
#   so its own `method_added` runs again for each of them.
# - A constant whose value an element or `plain` renders is read where the
#   run of output around it starts, so the run can be appended as static text
#   while the constant holds what it held when compiling. When reading it
#   raises, as for a constant since removed, or runs code, as an autoload or
#   `const_missing` does, the text before it in the run isn't appended yet.
#
# Methods a component gains from mixins aren't compiled, which only costs speed.
module Phlex::Compiler
	# Compiled code is evaluated under a path of its own so its line numbers
	# never collide with the file's, and each compilation of a file gets a new
	# one so exceptions from an old generation still map correctly.
	Generation = Data.define(:path, :lines)

	# What a compilation replaced, so one that fails partway through can put it
	# back: component => { name => [method, visibility, whether that visibility
	# was restored] }, what each component had inlined before it started, and
	# the generations it made.
	Rollback = Data.define(:methods, :inlined, :generations)

	# A live method and the line in the file being compiled that defines it.
	Target = Data.define(:component, :name, :line, :compiled, :replaced)

	# What reopening a definition's class and module statements reached.
	Probe = Data.define(:component, :method_resolver, :refinements, :nesting)

	MUTEX = Mutex.new

	# compiled path => the components whose methods that generation compiled,
	# held weakly so a reloaded class that's never forgotten can be collected
	GENERATION_COMPONENTS = {}

	# component => the exception that stopped it compiling on first render
	FAILURES = {}.compare_by_identity

	# component => true, for each forgotten component a generation still waits on
	FORGOTTEN = ObjectSpace::WeakMap.new

	# compiled paths of the last failed compilation's discarded generations
	DISCARDED = []

	DEFAULT_FAILURE_HANDLER = lambda do |component, error|
		warn "Phlex::Compiler couldn't compile #{component}, so it renders uncompiled: #{error.class}: #{error.message}\n\t#{error.backtrace&.first(5)&.join("\n\t")}"
	end

	PROBE_PATH = "(phlex compiler probe)"
	SCOPE_PATH = File.expand_path("compiler/scope.rb", __dir__)

	# Bindings handed over by compiler/scope.rb as it's loaded.
	SCOPES = []

	@enabled = true
	@recompiling = false
	@generations = 0
	@on_failure = DEFAULT_FAILURE_HANDLER

	def self.enabled? = @enabled

	# Compiled code builds splatted attributes with this rather than a Hash
	# literal, since before Ruby 3.4 `**nil` is only allowed in a call.
	def self.keywords(**keywords) = keywords

	# Compiled code escapes attribute values with this, so the match data gsub
	# sets stays out of the component's method, as at runtime.
	def self.escape_value(value) = value.gsub(Phlex::SGML::Attributes::UNSAFE_VALUE_CHARS, Phlex::SGML::Attributes::VALUE_ESCAPES)

	# Compiled code writes a Symbol attribute value with this, as the serialiser does.
	def self.symbol_value(symbol)
		name = symbol.name
		name = name.tr("_", "-") if name.include?("_")
		(name.include?('"') || name.include?("<") || name.include?(">")) ? name.gsub(Phlex::SGML::Attributes::UNSAFE_VALUE_CHARS, Phlex::SGML::Attributes::VALUE_ESCAPES) : name
	end

	# Whether reading a kit component's constant path raised the exception
	# because one of the path's own constants is private or missing, rather than
	# as one was loaded. Any Ractor can call it, so it takes its own reflection.
	def self.kit_constant_error?(exception, path)
		receiver, name = exception.receiver, exception.name
		return false unless Module === receiver

		constant = receiver.equal?(Object) ? name.name : "#{Module.instance_method(:name).bind_call(receiver)}::#{name}"
		path == constant || path.start_with?("#{constant}::")
	rescue ::ArgumentError
		# Raised by a NameError made without a receiver.
		false
	end

	# Compiled code yields to an element's block with this when the block can't
	# be inlined, as the element method yields to it.
	def self.yield_component(component) = yield(component)

	# Compiled code serialises one entry of a nested attribute hash with this,
	# as the runtime does within the whole hash.
	def self.nested_attributes(key, value, base)
		buffer = +""
		Phlex::SGML::Attributes.generate_nested_attributes({ key => value }, base, buffer)
		buffer
	end

	# Components compile on their first render unless the class, or the
	# nearest ancestor that says, says `compile false`. This is on by default.
	# A component that fails to compile is reported to `on_failure` once and
	# keeps rendering uncompiled, so a compiler bug costs speed, never a page.
	#
	# Only the main Ractor compiles. Other Ractors render a component as they
	# find it, without waiting for a compilation in progress, so compile with
	# `Phlex::Compiler.precompile` before starting them. Nor do they recompile
	# what inlined an element or helper they redefine on a class.
	def self.enable!(on_failure: DEFAULT_FAILURE_HANDLER)
		@on_failure = on_failure
		@enabled = true
		Phlex.__unsettle__
	end

	# Stops every component compiling on its first render, whatever its class says.
	def self.disable!
		@enabled = false
		Phlex.__unsettle__
	end

	# The compiler's own state on a class is read and written directly, so a
	# class overriding instance variable reflection can't change it.
	IVAR_GET = Kernel.instance_method(:instance_variable_get)
	IVAR_SET = Kernel.instance_method(:instance_variable_set)
	IVAR_DEFINED = Kernel.instance_method(:instance_variable_defined?)
	REMOVE_IVAR = Kernel.instance_method(:remove_instance_variable)
	FROZEN = Kernel.instance_method(:frozen?)

	def self.compiled?(component)
		IVAR_GET.bind_call(component, :@__phlex_compiled__) == true
	end

	# Runs on every render until the class is settled, so a component that's
	# compiled, failed to, can't be or says not to returns without the lock, and
	# doesn't wait for another to compile. A render the compiler itself causes, such as by autoloading
	# a class that's precompiled as it loads, is left to the next one. The
	# check is repeated under the lock, so two first renders racing each other
	# still compile and report once. A render that starts during a
	# recompilation takes the lock, and so waits for the new methods. The
	# handler runs outside it, since it may well render something.
	def self.compile_on_first_render(component, on_failure: @on_failure)
		return unless Phlex.__main_ractor__?

		# Read before anything it covers, so a change made meanwhile leaves the class unsettled.
		epoch = Phlex.__settling_epoch__

		# A recompilation replaces methods even while disabled, so a render still waits for it.
		return settle(component, epoch) if !@recompiling && (!@enabled || settled?(component))
		# Reached from inside a compilation, such as by a class it autoloads.
		return if MUTEX.owned?

		error = MUTEX.synchronize do
			return if !@enabled || settled?(component)

			failed = []

			begin
				compile_ancestry(component, only: COMPILES_ON_FIRST_RENDER, failed:)
				nil
			rescue StandardError, ScriptError, SystemStackError => e
				failed << component unless compiled?(component)
				failed.each { |klass| FAILURES[klass] = e }
				e
			end
		end

		on_failure.call(component, error) if error
	end

	# Phlex's own setting, even where a class defines a compile? of its own.
	COMPILE = Phlex::SGML.singleton_class.instance_method(:compile?)

	# An ancestor whose file failed isn't tried again for each of its subclasses.
	COMPILES_ON_FIRST_RENDER = -> (ancestor) { COMPILE.bind_call(ancestor) && !FAILURES.key?(ancestor) }

	def self.settled?(component)
		compiled?(component) || FAILURES.key?(component) || FROZEN.bind_call(component) || !COMPILE.bind_call(component)
	end

	# Lets the class render without asking again until the epoch changes. A
	# frozen class can't remember, so it asks each time.
	def self.settle(component, epoch)
		IVAR_SET.bind_call(component, :@__phlex_settled__, epoch) unless FROZEN.bind_call(component)
		nil
	end

	# Compiles the component as its first render would: unless it says
	# `compile false`, and reporting a failure to the handler once, which
	# leaves it rendering uncompiled. Use it before forking or starting Ractors.
	def self.precompile(component, on_failure: @on_failure)
		component!(component)

		compile_on_first_render(component, on_failure:)
	end

	# Drops what compiling the components recorded once a code reloader has
	# unloaded them: why they failed to compile, and the source maps of the
	# generations their methods were compiled into. A generation's map is kept
	# until each class that could run its methods, its owners and their
	# subclasses, has been forgotten. Pass every unloaded component at once.
	def self.forget(*components)
		components.each { |component| component!(component) }

		if (loaded = components.select { |component| live?(component) }).any?
			raise ArgumentError, "Can't forget #{loaded.join(', ')} because #{loaded.one? ? "it's" : "they're"} still loaded."
		end

		MUTEX.synchronize do
			components.each do |component|
				FAILURES.delete(component)
				FORGOTTEN[component] = true
			end

			Phlex.__unsettle__

			forgotten = -> (owner) { FORGOTTEN.key?(owner) && descendants_of(owner).all? { |descendant| FORGOTTEN.key?(descendant) } }

			compiled_paths = GENERATION_COMPONENTS.filter_map do |path, owners|
				done = owners.keys.select(&forgotten)
				done.each { |owner| owners.delete(owner) }
				path if owners.keys.empty?
			end

			compiled_paths.each { |path| GENERATION_COMPONENTS.delete(path) }
			Phlex.__remove_compiled_source_maps__(compiled_paths) if compiled_paths.any?

			# Only what a remaining generation could still be waiting on is remembered.
			# The unloaded classes that are kept are never listed, here or by
			# descendants, as a JIT can leave the list on the stack and so keep them alive.
			waiting = {}.compare_by_identity
			GENERATION_COMPONENTS.each_value { |owners| owners.keys.each { |owner| waiting[owner] = true } }
			done = []
			FORGOTTEN.each_key do |component|
				done << component if ANCESTORS.bind_call(component).none? { |ancestor| waiting.key?(ancestor) }
			end
			done.each { |component| FORGOTTEN.delete(component) }
		end
	end

	# Compiles the methods of the component and its Phlex ancestors wherever
	# they're defined. The files must already be loaded.
	def self.compile(component)
		component!(component)

		MUTEX.synchronize { compile_ancestry(component) }
	end

	# On first render, an ancestor that says `compile false` is left alone. An
	# explicit compile of a class that compiled on its first render goes on to
	# the ancestors that left alone.
	def self.compile_ancestry(component, only: nil, failed: [])
		return if FROZEN.bind_call(component)

		ancestors = phlex_ancestors(component).reject { |ancestor| FROZEN.bind_call(ancestor) || compiled?(ancestor) }
		ancestors.select!(&only) if only
		components = ancestors.select { |ancestor| live?(ancestor) }

		files = components.to_h { |ancestor| [ancestor, defining_files(ancestor)] }.compare_by_identity
		rollback = Rollback.new(
			methods: {}.compare_by_identity,
			inlined: components.to_h { |ancestor| [ancestor, INLINED.to_h { |name| [name, IVAR_GET.bind_call(ancestor, name)] }] }.compare_by_identity,
			generations: []
		)
		compiled_paths = []

		files.values.flatten.uniq.each do |path|
			compile_file(path, components:, rollback:)
			compiled_paths << path
		rescue StandardError, ScriptError, SystemStackError
			failed.concat(components.select { |ancestor| files[ancestor].include?(path) })

			# One whose files all compiled is marked compiled. The rest get back the
			# methods they had, so none is left compiled in some files.
			restored = ancestors.select do |ancestor|
				if !failed.include?(ancestor) && (files[ancestor] || []).all? { |file| compiled_paths.include?(file) }
					compiled!(ancestor)
					false
				elsif rollback.inlined.key?(ancestor)
					restore(ancestor, rollback)
				end
			end

			discard_generations(rollback.generations, restored)

			raise
		end

		ancestors.each { |ancestor| compiled!(ancestor) }
	end

	# A class compiled at last, such as explicitly after its first render
	# failed, no longer reports that failure.
	def self.compiled!(component)
		IVAR_SET.bind_call(component, :@__phlex_compiled__, true)
		FAILURES.delete(component)
	end

	# Why parts of the files defining the component and its Phlex ancestors are
	# left to the runtime, as Diagnostics::Diagnostic records in file order.
	# Nothing is compiled, and a compiled method is explained from its source
	# as it was before compiling.
	def self.explain(component)
		component!(component)

		ancestors = phlex_ancestors(component)

		# A failure is recorded on each class whose file failed, so it's explained
		# on the ancestor furthest up.
		failed = ancestors.select { |ancestor| FAILURES.key?(ancestor) }.reverse.uniq { |ancestor| FAILURES[ancestor].object_id }.reverse

		failures = failed.map do |ancestor|
			error = FAILURES[ancestor]
			Diagnostics::Diagnostic.new(path: constant_source_path(ancestor), line: nil, message: "compiling #{ancestor} raised #{error.class}: #{error.message}")
		end

		failures + ancestors.flat_map { |ancestor| defining_files(ancestor) }.uniq.flat_map do |path|
			diagnostics = Diagnostics.new(path, strict: false)
			FileCompiler.new(path, targets: targets(path, ancestors, recompile: true), diagnostics:, recompile: true).compile(parse(File.read(path), path))
			diagnostics.to_a
		end
	end

	# The Ruby the component and its Phlex ancestors compile to, file by file,
	# as compiling them now would install it, with the visibility compiling
	# restores declared in each class. Nothing is compiled, and a compiled
	# method is generated again from its source. It's for reading: each file's
	# part is a program of its own, evaluated in a scope of its own.
	def self.source(component)
		component!(component)

		ancestors = phlex_ancestors(component)

		# A compilation in progress has its methods' visibility restored once it's done.
		MUTEX.synchronize do
			ancestors.flat_map { |ancestor| defining_files(ancestor) }.uniq.filter_map do |path|
				parse_result, _results, formatting_result = generate(path, components: ancestors, recompile: true, inline: true, visibilities: true)
				next unless parse_result

				"#{magic_comments(parse_result)}# #{path}\n#{formatting_result.source}"
			end.join("\n")
		end
	end

	# Parses the file and compiles the components' definitions in it, without
	# evaluating them. Returns nothing when there's nothing to compile. With
	# visibilities, each class body ends by declaring its compiled methods'
	# visibility, which compile_file otherwise restores after evaluating them.
	def self.generate(path, components:, recompile:, inline:, visibilities: false, verify: false)
		parse_result = Prism.parse(without_byte_order_mark(File.read(path)), filepath: path)
		file_targets = targets(path, components, recompile:)
		file_compiler = FileCompiler.new(path, targets: file_targets, recompile:, inline:)
		results = file_compiler.compile(Refract::Converter.new.visit(parse_result.value)).reject { |result| result.compiled_snippets.empty? }
		return if results.empty?

		unchanged!(path, file_targets.values.map(&:component).uniq) if verify

		program = Refract::StatementsNode.new(
			body: [
				*file_compiler.usings,
				*results.map do |result|
					snippets = result.compiled_snippets
					snippets += visibility_declarations(result.visibilities) if visibilities
					wrap_in_namespace(result.namespace, snippets)
				end,
			]
		)

		[parse_result, results, Refract::Formatter.new(starting_line: 2).format_node(program)]
	end

	def self.visibility_declarations(visibilities)
		visibilities.filter_map do |name, visibility|
			parse("#{visibility}(#{name.inspect})", PROBE_PATH).statements.body.first unless visibility == :public
		end
	end

	# Compiles the methods that the given components, by default every loaded
	# one, define in an already-loaded file.
	def self.compile_file(path, components: loaded_components, recompile: false, inline: true, rollback: nil)
		return MUTEX.synchronize { compile_file(path, components:, recompile:, inline:, rollback:) } unless MUTEX.owned?

		unless File.exist?(path)
			raise ArgumentError, "Can’t compile #{path} because it doesn’t exist."
		end

		parse_result, results, formatting_result = generate(path, components:, recompile:, inline:, verify: true)
		return unless results

		compiled_path = -"#{path} (compiled #{@generations += 1})"

		lines = {}
		formatting_result.source_map.each_with_index do |original_line, generated_line|
			lines[generated_line] = original_line if original_line
		end

		owners = ObjectSpace::WeakMap.new
		results.each { |result| owners[result.component] = true }
		GENERATION_COMPONENTS[compiled_path] = owners

		# Added before the methods exist, so nothing running them finds a line unmapped.
		Phlex.__add_compiled_source_map__(compiled_path, Generation.new(path: -path, lines: lines.freeze))
		rollback.generations << compiled_path if rollback

		# Recorded before the methods exist too, so an evaluation that fails
		# partway through leaves nothing compiled that isn't.
		results.each do |result|
			if rollback
				replaced = (rollback.methods[result.component] ||= {})
				result.visibilities.each do |name, visibility|
					replaced[name] ||= [Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(result.component, name), visibility, false]
				end
			end

			inlined = IVAR_GET.bind_call(result.component, :@__phlex_inlined__) || Set.new
			IVAR_SET.bind_call(result.component, :@__phlex_inlined__, (inlined | result.inlined).freeze)

			inlined_svg = IVAR_GET.bind_call(result.component, :@__phlex_inlined_svg__) || Set.new
			IVAR_SET.bind_call(result.component, :@__phlex_inlined_svg__, (inlined_svg | result.inlined_svg).freeze)

			inlined_super = IVAR_GET.bind_call(result.component, :@__phlex_inlined_super__) || Set.new
			IVAR_SET.bind_call(result.component, :@__phlex_inlined_super__, (inlined_super | result.inlined_super).freeze)
		end

		without_redefinition_warnings do
			eval(
				"#{magic_comments(parse_result)}#{formatting_result.source}",
				scope,
				compiled_path,
				1
			)
		end

		results.each do |result|
			result.visibilities.each do |name, visibility|
				result.component.__send__(visibility, name) unless visibility == :public

				# From here the method's visibility is its own, and a rollback keeps it.
				rollback.methods[result.component][name][2] = true if rollback
			end
		end

		nil
	end

	# An edit that moves definitions is refused by the FileCompiler, with the
	# line. This catches the rest, such as a changed method body. It's checked
	# after the source is read, so an edit made while reading is caught too.
	def self.unchanged!(path, components)
		current = Phlex.__source_stamp__(path)

		components.each do |component|
			stamps = Phlex::SGML::IVAR_GET.bind_call(component, :@__phlex_source_stamps__) || {}

			unless stamps.key?(path)
				raise Error, "Can't compile #{path} for #{component} because Phlex didn't see its methods defined there, such as in another Ractor or under a `method_added` that doesn't call `super`, so it can't tell whether the file has changed since."
			end

			unless current && stamps[path] == current
				raise Error, "Can't compile #{path} for #{component} because the file has changed since it was loaded, so it no longer defines the methods #{component} is running."
			end
		end
	end

	# Called by Phlex::SGML when methods are defined on, removed from or mixed
	# into a class or singleton class. A compiled class above or below it that
	# inlined one of them is recompiled, and with the change now loaded it
	# stops inlining that name, so the change takes effect just as it would
	# have uncompiled. A class that inlined an svg block relying on one of them
	# on Phlex::SVG is recompiled too. An override on a single instance can't
	# be compiled for, so it's refused.
	def self.inlining_changed(target, names)
		if Phlex.__main_ractor__?
			return if MUTEX.owned?

			# A compilation in progress records what it inlined once it's installed.
			MUTEX.synchronize { nil } if MUTEX.locked?
		else
			# Another Ractor can't recompile a class, only refuse an instance override.
			return unless target.singleton_class?
		end

		# Another Ractor can't share the main one's reflection, so it takes its own.
		ivar_get = Phlex.__main_ractor__? ? IVAR_GET : Kernel.instance_method(:instance_variable_get)

		ancestors = Phlex.__main_ractor__? ? ANCESTORS.bind_call(target) : target.ancestors
		related = target.singleton_class? ? ancestors : ancestors + descendants_of(target)
		affected = related.select do |klass|
			(inlined = ivar_get.bind_call(klass, :@__phlex_inlined__)) && names.any? { |name| inlined.include?(name) }
		end

		# Where `super` goes from a class's own method only changes above it.
		unless target.singleton_class?
			affected |= [target, *descendants_of(target)].select do |klass|
				(inlined = ivar_get.bind_call(klass, :@__phlex_inlined_super__)) && names.any? { |name| inlined.include?(name) }
			end
		end

		if !target.singleton_class? && Phlex::SVG <= target
			affected |= loaded_components.select do |klass|
				(inlined = ivar_get.bind_call(klass, :@__phlex_inlined_svg__)) && names.any? { |name| inlined.include?(name) }
			end
		end

		return if affected.empty?

		if target.singleton_class?
			raise Error, "#{names.join(', ')} can't be redefined on a single instance: #{affected.join(', ')} compiled it inline. Redefine it on the class, before compiling."
		end

		if (frozen = affected.select { |klass| FROZEN.bind_call(klass) }).any?
			raise Error, "#{names.join(', ')} can't be redefined: #{frozen.join(', ')} compiled it inline and was frozen without Phlex::SGML.freeze restoring it."
		end

		affected.each { |component| recompile(component) }
	end

	# Compiles the component's methods again, replacing the compiled ones.
	def self.recompile(component, inline: true)
		MUTEX.synchronize do
			# Its subclasses render the methods being replaced too.
			@recompiling = true
			Phlex.__unsettle__
			forget_inlined(component)

			defining_files(component).each do |path|
				compile_file(path, components: [component], recompile: true, inline:)
			end
		ensure
			@recompiling = false
		end
	end

	DEFINE_METHOD = Module.instance_method(:define_method)

	INLINED = [:@__phlex_inlined__, :@__phlex_inlined_svg__, :@__phlex_inlined_super__].freeze

	# Puts back the methods a compilation that failed partway through replaced,
	# and what they inlined, returning whether all of it went back. What
	# couldn't keeps its record too, so a change to what it inlined still
	# recompiles it, or raises once frozen.
	def self.restore(component, rollback)
		restored = without_redefinition_warnings do
			(rollback.methods[component] || {}).map { |name, (method, visibility, settled)| restore_method(component, name, method, visibility, settled) }.all?
		end

		rollback.inlined[component].each do |name, value|
			value = (IVAR_GET.bind_call(component, name) || Set.new) | (value || Set.new) unless restored

			if value
				IVAR_SET.bind_call(component, name, value.freeze)
			elsif IVAR_DEFINED.bind_call(component, name)
				REMOVE_IVAR.bind_call(component, name)
			end
		end

		restored
	rescue FrozenError
		false
	end

	# The source maps of a failed compilation's generations are kept only for
	# the classes still running their methods. Those none still runs wait
	# until the next failed compilation, since a render that started before
	# the rollback may still be in one of their methods.
	def self.discard_generations(paths, components)
		discarded = paths.select do |path|
			next false unless (owners = GENERATION_COMPONENTS[path])

			components.each { |component| owners.delete(component) }
			owners.keys.empty?
		end

		discarded.each { |path| GENERATION_COMPONENTS.delete(path) }
		stale = DISCARDED.dup
		DISCARDED.replace(discarded)
		Phlex.__remove_compiled_source_maps__(stale) if stale.any?
	end

	# Only what compiling installed is put back, not what another thread defined
	# or removed meanwhile. Whatever goes wrong, such as a `method_added` that
	# raises or a class frozen meanwhile, leaves the rest to restore and the
	# compilation's own error the one raised. Ruby defines a method before
	# calling `method_added`, so its visibility is restored even then. Once a
	# compiled method's visibility was restored, it keeps whatever it has now,
	# which another thread may have changed since.
	def self.restore_method(component, name, method, visibility, settled)
		current = Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(component, name)
		return true if current == method || !Phlex.__compiled_source_maps__.key?(current.source_location&.first)

		visibility = visibility_of(component, name) if settled

		begin
			DEFINE_METHOD.bind_call(component, name, method)
		ensure
			component.__send__(visibility, name) if Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(component, name) == method
		end

		true
	rescue NameError
		# Removed meanwhile, so nothing compiled is left.
		true
	rescue StandardError, ScriptError, SystemStackError
		restored?(component, name, method)
	end

	PRIVATE_METHOD_DEFINED = Module.instance_method(:private_method_defined?)
	PROTECTED_METHOD_DEFINED = Module.instance_method(:protected_method_defined?)

	def self.visibility_of(component, name)
		if PRIVATE_METHOD_DEFINED.bind_call(component, name, false)
			:private
		elsif PROTECTED_METHOD_DEFINED.bind_call(component, name, false)
			:protected
		else
			:public
		end
	end

	def self.restored?(component, name, method)
		Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(component, name) == method
	rescue NameError
		true
	end

	def self.forget_inlined(component)
		INLINED.each do |name|
			REMOVE_IVAR.bind_call(component, name) if IVAR_DEFINED.bind_call(component, name)
		end
	end

	# Reinstalls the component's original definitions. A frozen class can't be
	# recompiled when something it inlined changes, so Phlex::SGML.freeze
	# restores a compiled class first.
	def self.decompile(component)
		recompile(component, inline: false)
	end

	# Reopens the class and module statements around a definition with nothing
	# inside but a call reporting the class reached, its nesting and the
	# refinements active there. The method resolver captures the file's
	# refinements, so element and helper lookup uses the same lexical scope as
	# the compiled definitions. The statements are copied without their
	# superclasses, so they only reopen.
	# Bind and call separately: TruffleRuby's bind_call loses the caller's refinements.
	def self.probe(namespace, usings: [])
		report = parse(<<~RUBY, PROBE_PATH).statements.body.first
			::Phlex::Compiler.__probe__(self, ->(component, name) {
				::Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind(component).call(name)
			}, ::Module.used_modules, ::Module.nesting)
		RUBY
		program = Refract::StatementsNode.new(body: [*usings, wrap_in_namespace(namespace, [report])])
		source = Refract::Formatter.new.format_node(program).source

		Thread.current[:__phlex_compiler_probe__] = nil
		eval(source, scope, PROBE_PATH, 1)
		Thread.current[:__phlex_compiler_probe__] or raise Error, "Reopening the class and module statements didn't reach a class body:\n#{source}"
	end

	# A fresh top-level binding, so refinements a compiled file activates stay
	# in it, as they would in a real file. TOPLEVEL_BINDING is shared, and a
	# `using` evaluated there applies to everything evaluated there after.
	def self.scope
		load SCOPE_PATH
		SCOPES.pop
	end

	def self.__probe__(component, method_resolver, refinements, nesting)
		Thread.current[:__phlex_compiler_probe__] = Probe.new(component:, method_resolver:, refinements:, nesting:)
	end

	# Whether the class is still the one its name refers to. After a reload the
	# old class object lingers, and reopening its name would reach the new one.
	# A constant waiting to be autoloaded isn't loaded, so it's never the class.
	def self.live?(component)
		return false unless (name = NAME.bind_call(component))

		name.split("::").reduce(Object) do |namespace, constant|
			return false unless Module === namespace && CONST_DEFINED.bind_call(namespace, constant, false) && !AUTOLOAD.bind_call(namespace, constant, false)

			CONST_GET.bind_call(namespace, constant, false)
		end.equal?(component)
	rescue NameError
		false
	end

	# Module's reflection is called directly, so a class overriding name can't
	# pass for another, nor a namespace hide or invent its constants.
	NAME = Module.instance_method(:name)
	CONST_DEFINED = Module.instance_method(:const_defined?)
	AUTOLOAD = Module.instance_method(:autoload?)
	CONST_GET = Module.instance_method(:const_get)

	def self.phlex_ancestors(component)
		ANCESTORS.bind_call(component).take_while { |ancestor| ancestor != Phlex::SGML }.select { |ancestor| Class === ancestor }
	end

	def self.loaded_components
		descendants_of(Phlex::SGML).select { |component| live?(component) }
	end

	# Class#subclasses is called directly, so a class overriding it can't hide
	# or invent descendants.
	SUBCLASSES = Class.instance_method(:subclasses)

	def self.descendants_of(component)
		SUBCLASSES.bind_call(component).flat_map { |subclass| [subclass, *descendants_of(subclass)] }
	end

	# The lines in the file that define the components' live methods. A method
	# that's already compiled is traced back through its generation's map, and
	# is a target again only when recompiling. An alias has the source location
	# of the method it copied, and a method made by `attr_reader` or
	# `define_method` has none of a `def`'s source to compile, so neither is a
	# target.
	def self.targets(path, components, recompile: false)
		components.each_with_object({}) do |component, targets|
			next if FROZEN.bind_call(component) || !live?(component)

			own_methods(component).each do |name|
				method = Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(component, name)
				next unless method.original_name == name && (location = method.source_location)

				source_path, line = location

				if (generation = Phlex.__compiled_source_maps__[source_path])
					next unless generation.path == path && (line = generation.lines[line])

					targets[line] = Target.new(component:, name:, line:, compiled: !recompile, replaced: true)
				elsif source_path == path && defined_by_def?(method)
					targets[line] = Target.new(component:, name:, line:, compiled: false, replaced: false)
				end
			end
		end
	end

	# Whether the method was made by a `def` in the file. Only CRuby can tell:
	# a method from `attr_reader` has no instruction sequence, one from
	# `define_method` has a block's, and one from a string evaluated with the
	# file's path, such as by `class_eval`, has no absolute path. Anything
	# else, or any method elsewhere, is assumed to be, so a change in how Ruby
	# labels them makes a `def` that one of those replaced refused, rather
	# than stopping compilation.
	def self.defined_by_def?(method)
		return true unless defined?(RubyVM::InstructionSequence)

		iseq = RubyVM::InstructionSequence.of(method)
		!iseq.nil? && !iseq.label.start_with?("block ") && !iseq.absolute_path.nil?
	end

	# Module's own method listings, called directly so a class overriding them
	# can't change what the compiler sees.
	METHOD_LISTS = [:instance_methods, :private_instance_methods, :protected_instance_methods].map { |list| Module.instance_method(list) }.freeze
	METHOD_DEFINED = [:method_defined?, :private_method_defined?, :protected_method_defined?].map { |check| Module.instance_method(check) }.freeze
	ANCESTORS = Module.instance_method(:ancestors)

	# The aliases, in the component or a descendant, that share a body with
	# the component's method, as [owner, name] pairs. A descendant isn't being
	# compiled, so it's reflected on without calling its own methods, which it
	# may have overridden. A copy made by `define_method` shares the body too
	# but isn't equal to the method, so they're matched by source location.
	def self.aliases_sharing(component, name)
		method = Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(component, name)

		[component, *descendants_of(component)].flat_map do |owner|
			names = METHOD_LISTS.flat_map { |list| list.bind_call(owner, false) }

			names.filter_map do |alias_name|
				next if alias_name == name

				candidate = Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(owner, alias_name)
				[owner, alias_name] if candidate.original_name == name && candidate.source_location == method.source_location
			end
		end
	end

	# The methods the component defines itself. `initialize` runs before the
	# component has any state to render into.
	def self.own_methods(component)
		names = METHOD_LISTS.flat_map { |list| list.bind_call(component, false) } - [:initialize]
		names.reject { |name| revisibilised?(component, name) }
	end

	# Changing the visibility of an inherited method lists it on the component,
	# with the component as its owner, but its source is still the ancestor's.
	def self.revisibilised?(component, name)
		location = Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(component, name).source_location

		ANCESTORS.bind_call(component).any? do |ancestor|
			next false if ancestor.equal?(component)

			defined = METHOD_DEFINED.any? { |check| check.bind_call(ancestor, name, false) }
			defined && Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(ancestor, name).source_location == location
		end
	end

	def self.defining_files(component)
		paths = own_methods(component).filter_map do |name|
			source_path = Phlex::UNBOUND_INSTANCE_METHOD_METHOD.bind_call(component, name).source_location&.first
			Phlex.__compiled_source_maps__[source_path]&.path || source_path
		end
		paths << constant_source_path(component)
		paths.compact.uniq.select { |path| File.exist?(path) }
	end

	# The file the class was first defined in, unless its name no longer
	# resolves to it, as after a code reload.
	def self.constant_source_path(component)
		return unless live?(component)

		Object.const_source_location(NAME.bind_call(component))&.first
	end

	def self.component!(component)
		unless Class === component && Phlex::SGML > component
			raise ArgumentError, "Expected a Phlex::SGML subclass, got #{component.inspect}."
		end
	end

	def self.parse(source, path)
		Refract::Converter.new.visit(Prism.parse(source, filepath: path).value)
	end

	# Replacing a method is the whole point, so the warning for it is noise.
	def self.without_redefinition_warnings
		verbose = $VERBOSE
		$VERBOSE = nil
		yield
	ensure
		$VERBOSE = verbose
	end

	BYTE_ORDER_MARK = "\xEF\xBB\xBF".b.freeze

	# Ruby drops a byte order mark before reading the encoding comment, but
	# Prism reads the mark as the encoding and ignores the comment.
	def self.without_byte_order_mark(source)
		source.b.start_with?(BYTE_ORDER_MARK) ? source.byteslice((BYTE_ORDER_MARK.bytesize)..) : source
	end

	# The generated source is always prefixed with exactly one line so the
	# line arithmetic stays the same whatever the file's magic comments are.
	# Emacs-style syntax lets the encoding and frozen string literal comments
	# share that line, which is the only place Ruby reads an encoding from.
	def self.magic_comments(parse_result)
		comments = ["coding: #{source_encoding(parse_result).name}"]
		frozen_string_literal = frozen_string_literal(parse_result)
		comments << "frozen_string_literal: #{frozen_string_literal}" unless frozen_string_literal.nil?
		"# -*- #{comments.join('; ')} -*-\n"
	end

	# Prism reports a binary file with valid UTF-8 in it as UTF-8, so the
	# encoding is read from the first two lines, the only ones Ruby reads it
	# from, with anything that isn't ASCII replaced.
	def self.source_encoding(parse_result)
		head = parse_result.source.source.b.each_line.first(2).join.gsub(/[^\x00-\x7F]/n, "?")
		Prism.parse(head).encoding
	end

	# Ruby only reads a frozen string literal comment from the comment block
	# before the first token, with the last valid one there winning. An
	# explicit false is forwarded too, since it isn't the same as no comment:
	# it overrides `--enable-frozen-string-literal` and unchills the strings.
	def self.frozen_string_literal(parse_result)
		first_token = first_token_offset(parse_result)

		comment = parse_result.magic_comments.reverse_each.find do |magic_comment|
			magic_comment.key_loc.start_offset < first_token &&
				magic_comment.key.tr("-", "_").casecmp?("frozen_string_literal") &&
				(magic_comment.value.casecmp?("true") || magic_comment.value.casecmp?("false"))
		end

		comment&.value&.casecmp?("true")
	end

	# The AST can't tell us where the first token is because it leaves out
	# tokens such as a lone semicolon, so the lexer's tokens are read instead.
	def self.first_token_offset(parse_result)
		Prism.lex(parse_result.source.source).value.each do |token, _state|
			next if token.type in :COMMENT | :NEWLINE | :IGNORED_NEWLINE | :EMBDOC_BEGIN | :EMBDOC_LINE | :EMBDOC_END

			return token.location.start_offset
		end

		raise Phlex::Compiler::Error, "Prism lexed #{parse_result.source.source.bytesize} bytes without an end of file token"
	end

	def self.wrap_in_namespace(namespace, body)
		namespace.reverse_each.reduce(Refract::StatementsNode.new(body:)) do |inner, scope|
			wrapped = Refract::StatementsNode.new(body: [inner])

			case scope
			in Refract::ClassNode then scope.copy(body: wrapped, superclass: nil)
			in Refract::ModuleNode then scope.copy(body: wrapped)
			end
		end
	end
end
