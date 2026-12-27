# frozen_string_literal: true

require "tmpdir"
require "weakref"
require "compiler_helper"

class CompilerLifecycleTest < Quickdraw::Test
	include CompilerHelper

	Phlex::Compiler

	def compiled_method?(component, name)
		Phlex.__compiled_source_maps__.key?(component.instance_method(name).source_location[0])
	end

	# Until the thread finishes or waits on a lock, for at most five seconds.
	def wait_until_blocked(thread)
		deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
		Thread.pass until !thread.alive? || thread.backtrace&.first(3)&.any? { |line| line.include?("synchronize") } || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
	end

	def with_component_files(files)
		Dir.mktmpdir do |dir|
			paths = files.map do |name, source|
				path = File.join(dir, name)
				File.write(path, source)
				path
			end

			paths.each { |path| load path }
			yield paths
		end
	end

	test "compiling twice leaves the first compilation in place" do
		with_component_files(
			"once.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleOnce < Phlex::HTML
					def view_template = div { "x" }
				end
			RUBY
		) do |(path)|
			Phlex::Compiler.compile(LifecycleOnce)
			first = LifecycleOnce.instance_method(:view_template).source_location
			assert compiled_method?(LifecycleOnce, :view_template)

			Phlex::Compiler.compile(LifecycleOnce)
			Phlex::Compiler.compile_file(path)
			assert_equal LifecycleOnce.instance_method(:view_template).source_location, first
			assert_equal LifecycleOnce.new.call, "<div>x</div>"
		end
	end

	test "compile covers methods defined in other files and in ancestors" do
		with_component_files(
			"parent.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleParent < Phlex::HTML
					def view_template
						header
						body_content
					end

					def header = h1 { "Parent" }
				end
			RUBY
			"child.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleChild < LifecycleParent
					def body_content = p { "Child" }
				end
			RUBY
			"child_extra.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleChild
					def footer = footer_content
					def footer_content = span { "Footer" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleChild)

			refute compiled_method?(LifecycleParent, :view_template) # nothing to inline
			assert compiled_method?(LifecycleParent, :header)
			assert compiled_method?(LifecycleChild, :body_content)
			assert compiled_method?(LifecycleChild, :footer_content)
			assert Phlex::Compiler.compiled?(LifecycleChild)
			assert Phlex::Compiler.compiled?(LifecycleParent)
			assert_equal LifecycleChild.new.call, "<h1>Parent</h1><p>Child</p>"
		end
	end

	test "a lazy render of a compiled component waits for a recompilation in progress" do
		with_component_files(
			"waits.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleWaits < Phlex::HTML
					def view_template = div { "waits" }
				end
			RUBY
		) do
			with_lazy_compilation do
				2.times { LifecycleWaits.call }
				assert Phlex::Compiler.compiled?(LifecycleWaits)
				assert_settled LifecycleWaits

				locked = Queue.new
				release = Queue.new
				Pause.gate = -> {
					Pause.gate = nil
					locked << true
					release.pop
				}
				recompiling = Thread.new { Phlex::Compiler.recompile(LifecycleWaits) }
				locked.pop

				render = Thread.new { LifecycleWaits.call }
				deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
				Thread.pass until render.status == "sleep" || !render.alive? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

				assert render.alive?
				release << true
				assert_equal render.value, "<div>waits</div>"
				recompiling.join
			ensure
				Pause.gate = nil
				release&.<< true
			end
		end
	end

	test "a lazy render of a compiled component doesn't wait for another component compiling" do
		with_component_files(
			"prompt.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecyclePrompt < Phlex::HTML
					def view_template = div { "prompt" }
				end
			RUBY
		) do
			with_lazy_compilation do
				LifecyclePrompt.call
				assert Phlex::Compiler.compiled?(LifecyclePrompt)

				locked = Queue.new
				release = Queue.new
				compiling = Thread.new do
					Phlex::Compiler::MUTEX.synchronize do
						locked << true
						release.pop
					end
				end
				locked.pop

				render = Thread.new { LifecyclePrompt.call }

				finished = render.join(2)
				release << true

				assert finished
				assert_equal render.value, "<div>prompt</div>"
				compiling.join
			ensure
				release&.<< true
			end
		end
	end

	test "a compiled method's source map exists by the time the method does" do
		with_component_files(
			"mapped.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleMapped < Phlex::HTML
					MAPPED = []

					def self.method_added(name)
						MAPPED << Phlex.__compiled_source_maps__.key?(instance_method(name).source_location[0])
						super
					end

					def view_template = div { "mapped" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleMapped)

			assert_equal LifecycleMapped::MAPPED, [false, true]
		end
	end

	test "lazy compilation compiles a component on its first render" do
		with_component_files(
			"lazy.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleLazy < Phlex::HTML
					def view_template = div { "lazy" }
				end
			RUBY
		) do
			refute compiled_method?(LifecycleLazy, :view_template)

			with_lazy_compilation do
				assert_equal LifecycleLazy.new.call, "<div>lazy</div>"
				assert compiled_method?(LifecycleLazy, :view_template)
				assert_equal LifecycleLazy.new.call, "<div>lazy</div>"
			end
		end
	end

	# Makes the compiler raise on demand, standing in for a compiler bug.
	module Sabotage
		def self.active = @active

		def self.active=(active)
			@active = active
		end

		def compile(node, **)
			raise((Class === Sabotage.active) ? Sabotage.active : RuntimeError, "sabotaged") if Sabotage.active

			super
		end
	end

	Phlex::Compiler::MethodCompiler.prepend(Sabotage)

	# Calls the gate, if set, as the compiler compiles each method.
	module Pause
		def self.gate = @gate

		def self.gate=(gate)
			@gate = gate
		end

		def compile(node, **)
			Pause.gate&.call

			super
		end
	end

	Phlex::Compiler::MethodCompiler.prepend(Pause)

	test "a component that fails to compile on first render is reported once and renders uncompiled" do
		with_component_files(
			"failing.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleFailing < Phlex::HTML
					def view_template = div { "still works" }
				end
			RUBY
		) do
			failures = []
			Sabotage.active = true
			# The handler renders the component itself, which must not deadlock on the compiler lock.
			with_lazy_compilation(on_failure: -> (component, error) { failures << [component, error.message, component.new.call] }) do
				assert_equal LifecycleFailing.new.call, "<div>still works</div>"
				assert_equal LifecycleFailing.new.call, "<div>still works</div>"
			ensure
				Sabotage.active = false
			end

			refute compiled_method?(LifecycleFailing, :view_template)
			assert_equal failures, [[LifecycleFailing, "sabotaged", "<div>still works</div>"]]
			assert_equal Phlex::Compiler.explain(LifecycleFailing).first.message, "compiling LifecycleFailing raised RuntimeError: sabotaged"

			assert_raises(RuntimeError) do
				Sabotage.active = true
				Phlex::Compiler.compile(LifecycleFailing)
			ensure
				Sabotage.active = false
			end
		end
	end

	test "a subclass overriding equal? after compilation stops guarded blocks trusting it" do
		with_component_files(
			"identity.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleIdentity < Phlex::HTML
					def view_template
						impostor = Object.new
						impostor.define_singleton_method(:br) { nil }
						impostor.instance_exec(&block_of { br })
						plain "ok"
					end

					def block_of(&block) = block
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleIdentity)
			assert_equal LifecycleIdentity.new.call, "ok"

			trusting = Class.new(LifecycleIdentity) { def equal?(_) = true }
			assert_equal trusting.new.call, "ok"
			assert_equal LifecycleIdentity.new.call, "ok"
		end
	end

	test "an element redefined after compilation takes effect by recompiling what inlined it" do
		with_component_files(
			"late.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleLate < Phlex::HTML
					def view_template
						div { "parent" }
						span { "kept" }
					end
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleLate)
			first = LifecycleLate.instance_method(:view_template).source_location
			assert compiled_method?(LifecycleLate, :view_template)
			assert_equal LifecycleLate.new.call, "<div>parent</div><span>kept</span>"

			subclass = Class.new(LifecycleLate) { def div(**, &) = plain("subclass div") }
			assert_equal subclass.new.call, "subclass div<span>kept</span>"
			assert_equal LifecycleLate.new.call, "<div>parent</div><span>kept</span>"

			# Recompiled, with span still inlined but div no longer.
			refute_equal LifecycleLate.instance_method(:view_template).source_location, first
			assert compiled_method?(LifecycleLate, :view_template)
			source = File.read(first[0].sub(/ \(compiled \d+\)\z/, ""))
			assert source.include?("div {")

			unrelated = LifecycleLate.new
			unrelated.define_singleton_method(:other) { nil }
			assert_equal unrelated.call, "<div>parent</div><span>kept</span>"

			# An override on one instance can't be compiled for, so it's refused.
			error = assert_raises(Phlex::Compiler::Error) do
				LifecycleLate.new.define_singleton_method(:span) { |**, &| plain("singleton span") }
			end
			assert_equal error.message, "span can't be redefined on a single instance: LifecycleLate compiled it inline. Redefine it on the class, before compiling."

			extended_span = Module.new { def span(**, &) = plain("extended span") }

			assert_raises(Phlex::Compiler::Error) do
				LifecycleLate.new.extend(extended_span)
			end

			# With nothing left to inline, the original definition is reinstalled.
			LifecycleLate.include(Module.new { def span(**, &) = plain("included span") })
			assert_equal LifecycleLate.new.call, "<div>parent</div>included span"
			assert_equal LifecycleLate.new.extend(extended_span).call, "<div>parent</div>extended span"
		end
	end

	test "re-registering an element after compilation renders its new tag" do
		with_component_files(
			"reregistered.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleReregistered < Phlex::HTML
					register_element :widget, tag: "old-widget"
					__register_void_element__ :marker, tag: "old-marker"

					def view_template
						widget { "x" }
						marker
					end
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleReregistered)
			assert_equal LifecycleReregistered.call, "<old-widget>x</old-widget><old-marker>"

			LifecycleReregistered.register_element :widget, tag: "new-widget"
			assert_equal LifecycleReregistered.call, "<new-widget>x</new-widget><old-marker>"

			LifecycleReregistered.__register_void_element__ :marker, tag: "new-marker"
			assert compiled_method?(LifecycleReregistered, :view_template)
			assert_equal LifecycleReregistered.call, "<new-widget>x</new-widget><new-marker>"
		end
	end

	test "recompiling leaves a method above a `using` that never compiled alone" do
		with_component_files(
			"boundary.rb" => <<~RUBY
				# frozen_string_literal: true
				module LifecycleShout
					refine(String) { def shout = upcase }
				end

				class LifecycleBoundary < Phlex::HTML
					def label = "label"
				end

				using LifecycleShout

				class LifecycleBoundary
					def view_template = div { label.shout }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleBoundary)
			assert compiled_method?(LifecycleBoundary, :view_template)
			assert_equal LifecycleBoundary.new.call, "<div>LABEL</div>"

			LifecycleBoundary.include(Module.new { def div(**, &) = plain("included div") })
			assert_equal LifecycleBoundary.new.call, "included div"
			refute compiled_method?(LifecycleBoundary, :label)
		end
	end

	test "an element defined on an ancestor after a descendant compiled takes effect in the descendant" do
		with_component_files(
			"ancestor.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleAncestor < Phlex::HTML
				end
			RUBY
			"descendant.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleDescendant < LifecycleAncestor
					def view_template = div { "descendant" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleDescendant)
			assert_equal LifecycleDescendant.new.call, "<div>descendant</div>"

			LifecycleAncestor.class_eval { def div(**, &) = plain("ancestor div") }
			assert_equal LifecycleDescendant.new.call, "ancestor div"
			assert compiled_method?(LifecycleDescendant, :view_template)

			LifecycleAncestor.include(Module.new { def plain(content) = super("included #{content}") })
			assert_equal LifecycleDescendant.new.call, "included ancestor div"
		end
	end

	test "a call kept as it was isn't recorded as inlined, so it can still be overridden on an instance" do
		with_component_files(
			"kept.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleKept < Phlex::HTML
					def view_template
						div("positional")
						span { "compiled" }
						section { @text ? "text" : div("positional") }
					end
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleKept)
			assert compiled_method?(LifecycleKept, :view_template)
			assert_equal LifecycleKept.instance_variable_get(:@__phlex_inlined__), Set[:span, :section, :block_given?]

			instance = LifecycleKept.new
			instance.define_singleton_method(:div) { |*, **, &| plain("singleton div") }
			assert_equal instance.call, "singleton div<span>compiled</span><section>singleton div</section>"

			assert_raises(Phlex::Compiler::Error) do
				LifecycleKept.new.define_singleton_method(:span) { |**, &| nil }
			end
		end
	end

	test "a component that formatted a number at compile time is recompiled when format_object changes" do
		with_component_files(
			"number.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleNumber < Phlex::HTML
					def view_template = div { 42 }
				end

				class LifecycleNumberChild < LifecycleNumber
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleNumber)
			assert LifecycleNumber.instance_variable_get(:@__phlex_inlined__).include?(:format_object)
			assert_equal LifecycleNumber.new.call, "<div>42</div>"

			LifecycleNumberChild.class_eval { private def format_object(object) = "child #{object}" }
			assert_equal LifecycleNumberChild.new.call, "<div>child 42</div>"
			assert_equal LifecycleNumber.new.call, "<div>42</div>"

			LifecycleNumber.class_eval { private def format_object(object) = "parent #{object}" }
			assert_equal LifecycleNumber.new.call, "<div>parent 42</div>"
		end
	end

	test "a constant that raises when read leaves out the text before it in its run" do
		with_component_files(
			"gone.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleGoneConstant < Phlex::HTML
					GONE = "gone"

					def view_template
						span { "a" }
						div { GONE }
					rescue NameError
						plain "rescued"
					end
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleGoneConstant)
			assert_equal LifecycleGoneConstant.new.call, "<span>a</span><div>gone</div>"

			LifecycleGoneConstant.__send__(:remove_const, :GONE)
			assert_equal LifecycleGoneConstant.new.call, "rescued"
		end
	end

	test "a constant that raises when read inside an element with dynamic attributes still closes it" do
		with_component_files(
			"gone.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleGoneInside < Phlex::HTML
					GONE = "gone"

					def view_template
						div(class: @class) { span { GONE } }
					rescue NameError
						plain "rescued"
					end
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleGoneInside)
			LifecycleGoneInside.__send__(:remove_const, :GONE)

			assert_equal LifecycleGoneInside.new.call, "<div><span></span></div>rescued"
		end
	end

	test "a component that inlined an svg block is recompiled when Phlex::SVG changes" do
		with_component_files(
			"icon.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleIcon < Phlex::HTML
					def view_template = svg { |s| s.path(d: "M0") }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleIcon)
			assert LifecycleIcon.instance_variable_get(:@__phlex_inlined_svg__).include?(:path)
			before = LifecycleIcon.instance_method(:view_template).source_location

			# Aliasing a method to itself redefines it without changing it.
			Phlex::SVG.class_eval { alias_method :path, :path }
			# Otherwise path is Phlex::SVG's own copy, which the compiler no longer inlines.
			defer { Phlex::SVG.remove_method(:path) }

			refute_equal LifecycleIcon.instance_method(:view_template).source_location, before
			assert_equal LifecycleIcon.new.call, %(<svg><path d="M0"></path></svg>)
		end
	end

	test "a component that inlined an svg block is recompiled when Phlex::SVG.new changes" do
		with_component_files(
			"icon.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleIconNew < Phlex::HTML
					def view_template = svg { |s| s.circle(r: 1) }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleIconNew)
			assert LifecycleIconNew.instance_variable_get(:@__phlex_inlined_svg__).include?(:new)
			before = LifecycleIconNew.instance_method(:view_template).source_location

			begin
				replace_svg_new

				refute_equal LifecycleIconNew.instance_method(:view_template).source_location, before
				refute LifecycleIconNew.instance_variable_get(:@__phlex_inlined_svg__)&.include?(:new)
				assert_equal LifecycleIconNew.new.call, %(<svg><circle r="1"></circle></svg>)

				Phlex::SVG.singleton_class.remove_method(:new)
				Phlex::Compiler.recompile(LifecycleIconNew)
				assert LifecycleIconNew.instance_variable_get(:@__phlex_inlined_svg__).include?(:new)

				Phlex::SVG.singleton_class.undef_method(:new)
				refute LifecycleIconNew.instance_variable_get(:@__phlex_inlined_svg__)&.include?(:new)
				assert_raises(NoMethodError) { LifecycleIconNew.new.call }

				restore_svg_new
				Phlex::Compiler.recompile(LifecycleIconNew)
				assert LifecycleIconNew.instance_variable_get(:@__phlex_inlined_svg__).include?(:new)

				Phlex::SVG.singleton_class.__send__(:private, :new)
				refute LifecycleIconNew.instance_variable_get(:@__phlex_inlined_svg__)&.include?(:new)
				assert_raises(NoMethodError) { LifecycleIconNew.new.call }
			ensure
				restore_svg_new
			end
		end
	end

	private def replace_svg_new
		Phlex::SVG.define_singleton_method(:new) do |*args, **kwargs, &block|
			allocate.tap { |svg| svg.__send__(:initialize, *args, **kwargs, &block) }
		end
	end

	# Replacing an undefined method is the only way to remove it on CRuby.
	private def restore_svg_new
		replace_svg_new
		Phlex::SVG.singleton_class.remove_method(:new)
	end

	test "a component that inlined an svg block is recompiled when Phlex::SVG redefines block_given?" do
		with_component_files(
			"icon.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleIconBlockGiven < Phlex::HTML
					def view_template = svg { |s| s.circle(r: 1) }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleIconBlockGiven)
			assert LifecycleIconBlockGiven.instance_variable_get(:@__phlex_inlined_svg__).include?(:block_given?)
			before = LifecycleIconBlockGiven.instance_method(:view_template).source_location

			begin
				Phlex::SVG.define_method(:block_given?) { false }

				refute_equal LifecycleIconBlockGiven.instance_method(:view_template).source_location, before
				refute LifecycleIconBlockGiven.instance_variable_get(:@__phlex_inlined_svg__)&.include?(:block_given?)
			ensure
				Phlex::SVG.remove_method(:block_given?)
			end
		end
	end

	test "a component that inlined an svg block is recompiled when what builds or renders Phlex::SVG changes" do
		with_component_files(
			"icon.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleIconSetup < Phlex::HTML
					def view_template = svg { |s| s.circle(r: 1) }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleIconSetup)
			inlined = -> { LifecycleIconSetup.instance_variable_get(:@__phlex_inlined_svg__)&.include?(:circle) }
			assert inlined.call

			begin
				Phlex::SVG.define_method(:initialize) { |*| raise "no svg" }
				refute inlined.call
				assert_raises(RuntimeError) { LifecycleIconSetup.new.call }
			ensure
				Phlex::SVG.remove_method(:initialize)
			end

			Phlex::Compiler.recompile(LifecycleIconSetup)
			assert inlined.call

			begin
				Phlex::SVG.__send__(:private, :internal_call)
				refute inlined.call
				assert_raises(NoMethodError) { LifecycleIconSetup.new.call }
			ensure
				Phlex::SVG.remove_method(:internal_call)
			end
		end
	end

	test "an svg block isn't inlined while Class#new is replaced" do
		with_component_files(
			"icon.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleIconClassNew < Phlex::HTML
					def view_template = svg { |s| s.circle(r: 1) }
				end
			RUBY
		) do
			Class.class_eval do
				alias_method :__lifecycle_new__, :new
				def new(...) = __lifecycle_new__(...)
			end

			Phlex::Compiler.compile(LifecycleIconClassNew)
			refute LifecycleIconClassNew.instance_variable_get(:@__phlex_inlined_svg__)&.include?(:circle)
			assert_equal LifecycleIconClassNew.new.call, %(<svg><circle r="1"></circle></svg>)
		ensure
			Class.class_eval do
				alias_method :new, :__lifecycle_new__
				remove_method :__lifecycle_new__
			end
		end
	end

	test "a class method doesn't recompile what inlined an instance method of the same name" do
		with_component_files(
			"divider.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleDivider < Phlex::HTML
					def view_template = div { "x" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleDivider)
			assert LifecycleDivider.instance_variable_get(:@__phlex_inlined__).include?(:div)
			before = LifecycleDivider.instance_method(:view_template).source_location

			LifecycleDivider.define_singleton_method(:div) { nil }

			assert_equal LifecycleDivider.instance_method(:view_template).source_location, before
		end
	end

	test "bare whitespace relies on block_given?, which its runtime method asks" do
		with_component_files(
			"whitespace.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleWhitespace < Phlex::HTML
					def view_template = whitespace
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleWhitespace)
			assert_equal LifecycleWhitespace.instance_variable_get(:@__phlex_inlined__), Set[:whitespace, :block_given?]
		end
	end

	test "freezing a compiled class restores its definitions, so it still follows changes above it" do
		with_component_files(
			"frozen_parent.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleFrozenParent < Phlex::HTML
				end
			RUBY
			"frozen_child.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleFrozenChild < LifecycleFrozenParent
					def view_template = div { "child" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleFrozenChild)
			assert_equal LifecycleFrozenChild.instance_variable_get(:@__phlex_inlined__), Set[:div, :block_given?]

			LifecycleFrozenChild.freeze
			assert LifecycleFrozenChild.frozen?
			assert_equal LifecycleFrozenChild.new.call, "<div>child</div>"
			assert_equal LifecycleFrozenChild.instance_variable_get(:@__phlex_inlined__), Set[]

			LifecycleFrozenParent.class_eval { def div(**, &) = plain("parent div") }
			assert_equal LifecycleFrozenChild.new.call, "parent div"
		end
	end

	test "refined elements keep their calls while unaffected elements compile" do
		with_component_files(
			"refined_elements.rb" => <<~RUBY,
				module LifecycleElementRefinements
					refine Phlex::HTML do
						def div(**attributes, &block) = span(**attributes, &block)
						def br(**attributes) = hr(**attributes)
					end
				end

				using LifecycleElementRefinements

				class LifecycleRefinedElements < Phlex::HTML
					def view_template
						div(class: "greeting") { "hello" }
						br(class: "break")
						section { div { "nested" } }
					end
				end
			RUBY
			"unrefined_elements.rb" => <<~RUBY
				class LifecycleUnrefinedElements < Phlex::HTML
					def view_template = div { "hello" }
				end
			RUBY
		) do
			expected = '<span class="greeting">hello</span><hr class="break"><section><span>nested</span></section>'
			assert_equal LifecycleRefinedElements.call, expected

			Phlex::Compiler.compile(LifecycleRefinedElements)
			Phlex::Compiler.compile(LifecycleUnrefinedElements)

			assert compiled_method?(LifecycleRefinedElements, :view_template)
			assert_equal LifecycleRefinedElements.call, expected
			assert_equal LifecycleRefinedElements.instance_variable_get(:@__phlex_inlined__), Set[:section, :block_given?]
			assert compiled_method?(LifecycleUnrefinedElements, :view_template)
			assert_equal LifecycleUnrefinedElements.call, "<div>hello</div>"
		end
	end

	test "refined helpers preserve their output and return values" do
		with_component_files(
			"refined_helpers.rb" => <<~RUBY
				module LifecycleHelperRefinements
					refine Phlex::SGML do
						def plain(value) = "refined " + value
						def safe(value) = super("<b>" + value + "</b>")
					end

					refine Phlex::HTML do
						def doctype = span { "doctype" }
					end
				end

				using LifecycleHelperRefinements

				class LifecycleRefinedHelpers < Phlex::HTML
					def view_template
						doctype
						div { plain "hello" }
						raw safe("hello")
					end
				end
			RUBY
		) do
			expected = "<span>doctype</span><div>refined hello</div><b>hello</b>"
			assert_equal LifecycleRefinedHelpers.call, expected

			Phlex::Compiler.compile(LifecycleRefinedHelpers)

			assert compiled_method?(LifecycleRefinedHelpers, :view_template)
			assert_equal LifecycleRefinedHelpers.call, expected
		end
	end

	test "a refinement of a descendant prevents inlining in an inherited method" do
		with_component_files(
			"refined_descendant.rb" => <<~RUBY
				class LifecycleRefinedParent < Phlex::HTML
				end

				class LifecycleRefinedChild < LifecycleRefinedParent
				end

				module LifecycleDescendantRefinements
					refine LifecycleRefinedChild do
						def div(**attributes, &block) = span(**attributes, &block)
					end
				end

				using LifecycleDescendantRefinements

				class LifecycleRefinedParent
					def view_template
						section { div { "hello" } }
					end
				end
			RUBY
		) do
			assert_equal LifecycleRefinedParent.call, "<section><div>hello</div></section>"
			assert_equal LifecycleRefinedChild.call, "<section><span>hello</span></section>"

			Phlex::Compiler.compile(LifecycleRefinedChild)

			assert compiled_method?(LifecycleRefinedParent, :view_template)
			assert_equal LifecycleRefinedParent.call, "<section><div>hello</div></section>"
			assert_equal LifecycleRefinedChild.call, "<section><span>hello</span></section>"
		end
	end

	test "refinements of the methods the resolver calls don't break compilation" do
		with_component_files(
			"refined_call.rb" => <<~RUBY,
				module LifecycleCallRefinements
					refine(Method) { def call(*) = :refined }
				end

				using LifecycleCallRefinements

				class LifecycleRefinedCall < Phlex::HTML
					def view_template = div { "hello" }
				end
			RUBY
			"refined_bind.rb" => <<~RUBY
				module LifecycleBindRefinements
					refine(UnboundMethod) { def bind(*) = :refined }

					refine Phlex::HTML do
						def div(**attributes, &block) = span(**attributes, &block)
					end
				end

				using LifecycleBindRefinements

				class LifecycleRefinedBind < Phlex::HTML
					def view_template = div { "hello" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleRefinedCall)
			Phlex::Compiler.compile(LifecycleRefinedBind)

			refute LifecycleRefinedCall.instance_variable_get(:@__phlex_inlined__)
			assert_equal LifecycleRefinedCall.call, "<div>hello</div>"
			refute LifecycleRefinedBind.instance_variable_get(:@__phlex_inlined__)
			assert_equal LifecycleRefinedBind.call, "<span>hello</span>"
		end
	end

	test "a refinement used by one compiled file doesn't reach another" do
		with_component_files(
			"refined.rb" => <<~RUBY,
				# frozen_string_literal: true
				module LifecycleShout
					refine(String) { def shout = upcase + "!" }
				end

				using LifecycleShout

				class LifecycleRefined < Phlex::HTML
					def view_template = div { "hi".shout }
				end
			RUBY
			"unrefined.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleUnrefined < Phlex::HTML
					def view_template = div { "hi".respond_to?(:shout).to_s }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleRefined)
			Phlex::Compiler.compile(LifecycleUnrefined)

			assert_equal LifecycleRefined.new.call, "<div>HI!</div>"
			assert_equal LifecycleUnrefined.new.call, "<div>false</div>"
		end
	end

	test "include and prepend still return the class, and only the component's own methods are compiled" do
		with_component_files(
			"mixed_in.rb" => <<~RUBY
				# frozen_string_literal: true
				module LifecycleMixin
					def content = span { "mixin" }
				end

				class LifecycleMixedIn < Phlex::HTML
					def view_template
						div { content }
						flush
					end
				end
			RUBY
		) do
			assert LifecycleMixedIn.include(LifecycleMixin).equal?(LifecycleMixedIn)
			assert LifecycleMixedIn.prepend(Module.new).equal?(LifecycleMixedIn)
			LifecycleMixedIn.__send__(:private, :content)

			Phlex::Compiler.compile(LifecycleMixedIn)

			assert compiled_method?(LifecycleMixedIn, :view_template)
			refute compiled_method?(LifecycleMixedIn, :content)
			assert_equal LifecycleMixedIn.new.call, "<div><span>mixin</span></div>"

			# flush was recognised but kept as a call, so overriding it is fine.
			instance = LifecycleMixedIn.new
			instance.define_singleton_method(:flush) { nil }
			assert_equal instance.call, "<div><span>mixin</span></div>"
		end
	end

	test "exceptions map to the right line after the file is reloaded with more lines" do
		with_component_files(
			"reloaded.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleReloaded < Phlex::HTML
					def view_template = div { "x" }
				end
			RUBY
		) do |(path)|
			Phlex::Compiler.compile(LifecycleReloaded)
			Object.__send__(:remove_const, :LifecycleReloaded)

			File.write(path, <<~RUBY)
				# frozen_string_literal: true
				class LifecycleReloaded < Phlex::HTML
					def view_template = div { boom }

					def boom
						raise "boom"
					end
				end
			RUBY
			load path
			Phlex::Compiler.compile(LifecycleReloaded)

			error = assert_raises(RuntimeError) { LifecycleReloaded.new.call }
			assert_equal error.backtrace.grep(/reloaded\.rb:\d+/).first[/:(\d+):/, 1], "6"
		end
	end

	test "a block built before rendering reads the state when it's called, and maps its exceptions" do
		with_component_files(
			"early_block.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleEarlyBlock < Phlex::HTML
					def initialize(fail: false)
						@fail = fail
						@footer = footer
					end

					def view_template = div(&@footer)

					private def footer
						proc do
							span { "footer" }
							raise "boom" if @fail
						end
					end
				end
			RUBY
		) do
			assert_equal LifecycleEarlyBlock.new.call, "<div><span>footer</span></div>"

			Phlex::Compiler.compile(LifecycleEarlyBlock)
			assert compiled_method?(LifecycleEarlyBlock, :footer)

			assert_equal LifecycleEarlyBlock.new.call, "<div><span>footer</span></div>"

			error = assert_raises(RuntimeError) { LifecycleEarlyBlock.new(fail: true).call }
			assert_equal error.backtrace.first[/early_block\.rb:(\d+):/, 1], "13"
			refute error.backtrace.any? { |line| line.include?("(compiled") }
		end
	end

	test "cache keys are the same before and after compilation" do
		with_component_files(
			"cached.rb" => <<~RUBY
				# frozen_string_literal: true
				require "json"

				class LifecycleCached < Phlex::HTML
					STORE = Class.new do
						attr_reader :keys

						def initialize = @keys = []

						def fetch(key)
							@keys << key
							yield
						end
					end.new

					def view_template
						cache(:a) { div { "cached" } }
					end

					private def cache_store = STORE
				end
			RUBY
		) do
			LifecycleCached.new.call
			Phlex::Compiler.compile(LifecycleCached)
			LifecycleCached.new.call

			assert compiled_method?(LifecycleCached, :view_template)
			assert_equal LifecycleCached::STORE.keys.uniq.length, 1
		end
	end

	test "anonymous and frozen components are left alone" do
		component = Class.new(Phlex::HTML) do
			def view_template = div { "anon" }
		end

		Phlex::Compiler.compile(component)
		assert Phlex::Compiler.compiled?(component)
		assert_equal component.new.call, "<div>anon</div>"

		frozen = Class.new(Phlex::HTML) do
			def view_template = div { "frozen" }
		end.freeze

		Phlex::Compiler.compile(frozen)
		refute Phlex::Compiler.compiled?(frozen)
		assert_equal frozen.new.call, "<div>frozen</div>"
	end

	test "a class whose constant was removed still renders lazily" do
		with_component_files(
			"gone.rb" => <<~RUBY
				# frozen_string_literal: true
				module LifecycleGone
					class View < Phlex::HTML
						def view_template = div { "gone" }
					end
				end
			RUBY
		) do
			old = LifecycleGone::View
			Object.__send__(:remove_const, :LifecycleGone)

			with_lazy_compilation do
				assert_equal old.new.call, "<div>gone</div>"
			end
		end
	end

	test "a descendant that undefines an element doesn't stop the parent compiling" do
		with_component_files(
			"undef.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleUndefParent < Phlex::HTML
					def view_template
						div { "d" }
						span { "s" }
					end
				end

				class LifecycleUndefChild < LifecycleUndefParent
					undef_method :span
					def view_template = plain("fine")
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleUndefParent)
			assert compiled_method?(LifecycleUndefParent, :view_template)
			assert_equal LifecycleUndefParent.new.call, "<div>d</div><span>s</span>"
			assert_equal LifecycleUndefChild.new.call, "fine"
		end
	end

	test "precompiling compiles a component as its first render would, reporting a failure rather than raising" do
		with_component_files(
			"precompiled.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecyclePrecompiled < Phlex::HTML
					def view_template = div { "compiled" }
				end
			RUBY
			"precompile_failing.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecyclePrecompileFailing < Phlex::HTML
					def view_template = div { "still works" }
				end
			RUBY
		) do
			with_lazy_compilation { Phlex::Compiler.precompile(LifecyclePrecompiled) }
			assert compiled_method?(LifecyclePrecompiled, :view_template)

			failures = []
			on_failure = -> (component, error) { failures << [component, error.message] }
			with_lazy_compilation do
				Sabotage.active = true
				Phlex::Compiler.precompile(LifecyclePrecompileFailing, on_failure:)
				Phlex::Compiler.precompile(LifecyclePrecompileFailing, on_failure:)
			ensure
				Sabotage.active = false
			end

			refute compiled_method?(LifecyclePrecompileFailing, :view_template)
			assert_equal failures, [[LifecyclePrecompileFailing, "sabotaged"]]
			assert_equal LifecyclePrecompileFailing.new.call, "<div>still works</div>"
		end
	end

	test "forgetting an unloaded component drops its compiled source maps and failures" do
		with_component_files(
			"forgotten.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleForgotten < Phlex::HTML
					def view_template = div { "x" }
				end
			RUBY
			"forgotten_failing.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleForgottenFailing < Phlex::HTML
					def view_template = div { "x" }
				end
			RUBY
		) do
			forgotten = LifecycleForgotten
			Phlex::Compiler.compile(forgotten)
			compiled_path = forgotten.instance_method(:view_template).source_location[0]
			assert Phlex.__compiled_source_maps__.key?(compiled_path)

			failing = LifecycleForgottenFailing
			with_lazy_compilation do
				Sabotage.active = true
				Phlex::Compiler.precompile(failing, on_failure: -> (*) {})
			ensure
				Sabotage.active = false
			end
			assert Phlex::Compiler::FAILURES.key?(failing)

			Object.__send__(:remove_const, :LifecycleForgotten)
			Object.__send__(:remove_const, :LifecycleForgottenFailing)
			Phlex::Compiler.forget(forgotten)
			Phlex::Compiler.forget(failing)

			refute Phlex.__compiled_source_maps__.key?(compiled_path)
			refute Phlex::Compiler::FAILURES.key?(failing)
		end
	end

	test "forgetting an unloaded component keeps source maps another live component still uses" do
		with_component_files(
			"shared.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSharedGone < Phlex::HTML
					def view_template = div { "gone" }
				end

				class LifecycleSharedLive < Phlex::HTML
					def view_template = div { "live" }
				end
			RUBY
		) do
			gone = LifecycleSharedGone
			live = LifecycleSharedLive
			Phlex::Compiler.compile_file(gone.instance_method(:view_template).source_location[0], components: [gone, live])
			compiled_path = live.instance_method(:view_template).source_location[0]
			assert_equal gone.instance_method(:view_template).source_location[0], compiled_path

			Object.__send__(:remove_const, :LifecycleSharedGone)
			Phlex::Compiler.forget(gone)
			assert Phlex.__compiled_source_maps__.key?(compiled_path)

			Object.__send__(:remove_const, :LifecycleSharedLive)
			Phlex::Compiler.forget(live)
			refute Phlex.__compiled_source_maps__.key?(compiled_path)
		end
	end

	test "forgetting a recompiled component drops every generation it was compiled into" do
		with_component_files(
			"recompiled.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRecompiledGone < Phlex::HTML
					def view_template = div { "gone" }
				end
			RUBY
		) do
			component = LifecycleRecompiledGone
			Phlex::Compiler.compile(component)
			first = component.instance_method(:view_template).source_location[0]
			Phlex::Compiler.recompile(component)
			second = component.instance_method(:view_template).source_location[0]
			refute_equal first, second

			Object.__send__(:remove_const, :LifecycleRecompiledGone)
			Phlex::Compiler.forget(component)

			refute Phlex.__compiled_source_maps__.key?(first)
			refute Phlex.__compiled_source_maps__.key?(second)
		end
	end

	test "forgetting a component keeps the source maps its live subclasses inherit" do
		with_component_files(
			"inherited.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleForgottenParent < Phlex::HTML
					def view_template = div { "inherited" }
				end

				class LifecycleLiveChild < LifecycleForgottenParent
				end
			RUBY
		) do
			parent = LifecycleForgottenParent
			Phlex::Compiler.compile(parent)
			compiled_path = parent.instance_method(:view_template).source_location[0]

			Object.__send__(:remove_const, :LifecycleForgottenParent)
			Phlex::Compiler.forget(parent)

			assert Phlex.__compiled_source_maps__.key?(compiled_path)
		end
	end

	test "forgetting a component that shares a generation stops the compiler holding on to it" do
		with_component_files(
			"released.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleReleased < Phlex::HTML
					def view_template = div { "released" }
				end

				class LifecycleSharedKept < Phlex::HTML
					def view_template = div { "kept" }
				end
			RUBY
		) do
			released = LifecycleReleased
			kept = LifecycleSharedKept
			Phlex::Compiler.compile_file(released.instance_method(:view_template).source_location[0], components: [released, kept])
			compiled_path = kept.instance_method(:view_template).source_location[0]

			Object.__send__(:remove_const, :LifecycleReleased)
			Phlex::Compiler.forget(released)

			assert_equal Phlex::Compiler::GENERATION_COMPONENTS[compiled_path].keys, [kept]
		end
	end

	test "forgetting the last subclass releases the source maps its forgotten parent kept" do
		with_component_files(
			"deferred.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleDeferredParent < Phlex::HTML
					def view_template = div { "deferred" }
				end

				class LifecycleDeferredChild < LifecycleDeferredParent
				end
			RUBY
		) do
			parent = LifecycleDeferredParent
			child = LifecycleDeferredChild
			Phlex::Compiler.compile(parent)
			compiled_path = parent.instance_method(:view_template).source_location[0]

			Object.__send__(:remove_const, :LifecycleDeferredParent)
			Phlex::Compiler.forget(parent)
			assert Phlex.__compiled_source_maps__.key?(compiled_path)

			Object.__send__(:remove_const, :LifecycleDeferredChild)
			Phlex::Compiler.forget(child)
			refute Phlex.__compiled_source_maps__.key?(compiled_path)
			refute Phlex::Compiler::GENERATION_COMPONENTS.key?(compiled_path)
		end
	end

	test "forgetting a component keeps a shared generation another owner's live subclass inherits" do
		with_component_files(
			"shared_inherited.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSharedForgotten < Phlex::HTML
					def view_template = div { "forgotten" }
				end

				class LifecycleSharedParent < Phlex::HTML
					def view_template = div { "parent" }
				end

				class LifecycleSharedChild < LifecycleSharedParent
				end
			RUBY
		) do
			forgotten = LifecycleSharedForgotten
			parent = LifecycleSharedParent
			Phlex::Compiler.compile_file(parent.instance_method(:view_template).source_location[0], components: [forgotten, parent])
			compiled_path = parent.instance_method(:view_template).source_location[0]

			Object.__send__(:remove_const, :LifecycleSharedParent)
			Object.__send__(:remove_const, :LifecycleSharedForgotten)
			Phlex::Compiler.forget(forgotten)

			assert Phlex.__compiled_source_maps__.key?(compiled_path)
			assert_equal Phlex::Compiler::GENERATION_COMPONENTS[compiled_path].keys, [parent]
		end
	end

	test "forgetting components doesn't autoload what replaced them" do
		with_component_files(
			"autoloaded.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleAutoloadedGone < Phlex::HTML
					def view_template = div { "gone" }
				end

				class LifecycleAutoloadedOther < Phlex::HTML
					def view_template = div { "other" }
				end
			RUBY
			"replacement.rb" => <<~RUBY
				# frozen_string_literal: true
				$lifecycle_replacement_loaded = true
			RUBY
		) do |(path, replacement)|
			gone = LifecycleAutoloadedGone
			other = LifecycleAutoloadedOther
			Phlex::Compiler.compile_file(path, components: [gone, other])
			$lifecycle_replacement_loaded = false

			Object.__send__(:remove_const, :LifecycleAutoloadedGone)
			Object.__send__(:remove_const, :LifecycleAutoloadedOther)
			Object.autoload(:LifecycleAutoloadedGone, replacement)
			Object.autoload(:LifecycleAutoloadedOther, replacement)
			Phlex::Compiler.forget(gone, other)

			refute $lifecycle_replacement_loaded
			refute Phlex::Compiler::GENERATION_COMPONENTS.key?(other.instance_method(:view_template).source_location[0])
		ensure
			Object.__send__(:remove_const, :LifecycleAutoloadedGone) if Object.autoload?(:LifecycleAutoloadedGone)
			Object.__send__(:remove_const, :LifecycleAutoloadedOther) if Object.autoload?(:LifecycleAutoloadedOther)
		end
	end

	test "forgetting a component keeps the source maps of another unloaded component that isn't forgotten yet" do
		with_component_files(
			"first.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleFirstGone < Phlex::HTML
					def view_template = div { "first" }
				end
			RUBY
			"second.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSecondGone < Phlex::HTML
					def view_template = div { "second" }
				end
			RUBY
		) do
			first = LifecycleFirstGone
			second = LifecycleSecondGone
			Phlex::Compiler.compile(first)
			Phlex::Compiler.compile(second)
			compiled_path = second.instance_method(:view_template).source_location[0]

			Object.__send__(:remove_const, :LifecycleFirstGone)
			Object.__send__(:remove_const, :LifecycleSecondGone)
			Phlex::Compiler.forget(first)
			assert Phlex.__compiled_source_maps__.key?(compiled_path)

			Phlex::Compiler.forget(second)
			refute Phlex.__compiled_source_maps__.key?(compiled_path)
		end
	end

	test "forgetting a component keeps the source maps an anonymous subclass inherits" do
		with_component_files(
			"anonymous_parent.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleAnonymousParent < Phlex::HTML
					def view_template = div { "inherited" }
				end
			RUBY
		) do
			parent = LifecycleAnonymousParent
			child = Class.new(parent)
			Phlex::Compiler.compile(parent)
			compiled_path = parent.instance_method(:view_template).source_location[0]

			Object.__send__(:remove_const, :LifecycleAnonymousParent)
			Phlex::Compiler.forget(parent)
			assert Phlex.__compiled_source_maps__.key?(compiled_path)

			Phlex::Compiler.forget(child)
			refute Phlex.__compiled_source_maps__.key?(compiled_path)
		end
	end

	test "an ancestor that can't be compiled is reported once, not again for each subclass" do
		with_component_files(
			"failing_parent.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleFailingParent < Phlex::HTML
					def view_template = delegate("parent")

					ruby2_keywords def delegate(*args) = div { plain(*args) }
				end

				class LifecycleFailingFirst < LifecycleFailingParent
					def view_template = span { "first" }
				end

				class LifecycleFailingSecond < LifecycleFailingParent
					def view_template = span { "second" }
				end
			RUBY
		) do
			reports = []
			on_failure = -> (component, _error) { reports << component }

			with_lazy_compilation do
				Phlex::Compiler.precompile(LifecycleFailingFirst, on_failure:)
				Phlex::Compiler.precompile(LifecycleFailingSecond, on_failure:)
				3.times { Phlex::Compiler.precompile(Class.new(LifecycleFailingParent), on_failure:) }
			end

			assert_equal reports, [LifecycleFailingFirst]
			assert compiled_method?(LifecycleFailingSecond, :view_template)
			assert_equal LifecycleFailingSecond.new.call, "<span>second</span>"
			assert_equal Phlex::Compiler.explain(LifecycleFailingFirst).map(&:message).grep(/\Acompiling/), ["compiling LifecycleFailingParent raised Phlex::Compiler::Error: #{Phlex::Compiler::FAILURES[LifecycleFailingParent].message}"]
		end
	end

	test "running out of stack while compiling is reported, and the component renders uncompiled" do
		with_component_files(
			"stack.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleStack < Phlex::HTML
					def view_template = div { "stack" }
				end
			RUBY
		) do
			failures = []

			with_lazy_compilation do
				Sabotage.active = SystemStackError
				Phlex::Compiler.precompile(LifecycleStack, on_failure: -> (component, error) { failures << [component, error.class] })
			ensure
				Sabotage.active = false
			end

			assert_equal failures, [[LifecycleStack, SystemStackError]]
			assert_equal LifecycleStack.new.call, "<div>stack</div>"
		end
	end

	test "a class overriding name doesn't change which component the compiler compiles" do
		with_component_files(
			"named.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleNamedBase < Phlex::HTML
					def self.name = "LifecycleNamedBase"

					def view_template = div { "base" }
				end

				class LifecycleNamedSub < LifecycleNamedBase
					def view_template = span { "sub" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleNamedSub)

			assert compiled_method?(LifecycleNamedSub, :view_template)
		end
	end

	test "a component loaded while another compiles, and precompiled as it loads, waits for its first render" do
		with_component_files(
			"outer.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleOuter < Phlex::HTML
					def view_template = div { "outer" }
				end
			RUBY
			"inner.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleInner < Phlex::HTML
					def view_template = span { "inner" }
				end
			RUBY
		) do
			failures = []
			on_failure = -> (component, error) { failures << [component, error.class] }

			with_lazy_compilation do
				Pause.gate = -> { Phlex::Compiler.precompile(LifecycleInner, on_failure:) }
				Phlex::Compiler.precompile(LifecycleOuter, on_failure:)
			ensure
				Pause.gate = nil
			end

			assert_equal failures, []
			assert compiled_method?(LifecycleOuter, :view_template)
			refute compiled_method?(LifecycleInner, :view_template)

			with_lazy_compilation { assert_equal LifecycleInner.new.call, "<span>inner</span>" }
			assert compiled_method?(LifecycleInner, :view_template)
		end
	end

	test "a subclass whose own file compiled is marked compiled when its parent's file fails" do
		with_component_files(
			"partial_parent.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecyclePartialParent < Phlex::HTML
					def view_template = delegate("parent")

					ruby2_keywords def delegate(*args) = div { plain(*args) }
				end
			RUBY
			"partial_child.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecyclePartialChild < LifecyclePartialParent
					def view_template = div { "child" }
				end
			RUBY
		) do
			reports = []

			with_lazy_compilation do
				Phlex::Compiler.precompile(LifecyclePartialChild, on_failure: -> (component, _error) { reports << component })
			end

			assert_equal reports, [LifecyclePartialChild]
			assert compiled_method?(LifecyclePartialChild, :view_template)
			assert Phlex::Compiler.compiled?(LifecyclePartialChild)
			refute Phlex::Compiler.compiled?(LifecyclePartialParent)
			assert Phlex::Compiler::FAILURES.key?(LifecyclePartialParent)
			refute Phlex::Compiler::FAILURES.key?(LifecyclePartialChild)

			LifecyclePartialChild.freeze
			LifecyclePartialParent.class_eval { def div(**, &) = super(class: "redefined", &) }
			assert_equal LifecyclePartialChild.new.call, %(<div class="redefined">child</div>)
		end
	end

	test "a component reopened in a file that fails is left uncompiled in the files that compiled" do
		with_component_files(
			"split_parent.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleSplitParent < Phlex::HTML
				end
			RUBY
			"split_first.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleSplit < LifecycleSplitParent
					def view_template = div { "first" }
				end
			RUBY
			"split_second.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSplit
					ruby2_keywords def delegate(*args) = plain(*args)
					private :delegate
				end
			RUBY
		) do
			reports = []

			with_lazy_compilation(on_failure: -> (component, _error) { reports << component }) do
				assert_equal LifecycleSplit.new.call, "<div>first</div>"
			end

			assert_equal reports, [LifecycleSplit]
			refute Phlex::Compiler.compiled?(LifecycleSplit)
			refute compiled_method?(LifecycleSplit, :view_template)
			assert_equal LifecycleSplit.instance_variable_get(:@__phlex_inlined__), nil
			assert LifecycleSplit.private_method_defined?(:delegate)

			LifecycleSplitParent.class_eval { def div(**, &) = plain("parent div") }
			assert_equal LifecycleSplit.new.call, "parent div"
		end
	end

	test "a component that fails to compile partway through is left uncompiled by an explicit compile" do
		with_component_files(
			"explicit_split_first.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleExplicitSplit < Phlex::HTML
					def view_template = div { heading }

					protected def heading = h1 { "first" }
				end
			RUBY
			"explicit_split_second.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleExplicitSplit
					ruby2_keywords def delegate(*args) = plain(*args)
					private :delegate
				end
			RUBY
		) do
			assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleExplicitSplit) }
			refute Phlex::Compiler.compiled?(LifecycleExplicitSplit)
			refute compiled_method?(LifecycleExplicitSplit, :view_template)
			refute compiled_method?(LifecycleExplicitSplit, :heading)
			assert_equal LifecycleExplicitSplit.instance_variable_get(:@__phlex_inlined__), nil
			assert LifecycleExplicitSplit.protected_method_defined?(:heading)
			without_lazy_compilation { assert_equal LifecycleExplicitSplit.new.call, "<div><h1>first</h1></div>" }
		end
	end

	test "a parent rolled back with its failing subclass is compiled in full by a sibling" do
		with_component_files(
			"rolled_back_parent.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleRolledBackParent < Phlex::HTML
					def heading = h1 { "parent" }
				end

				class LifecycleRolledBackChild < LifecycleRolledBackParent
					def view_template = div { heading }
				end
			RUBY
			"rolled_back_child.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleRolledBackChild
					ruby2_keywords def delegate(*args) = plain(*args)
					private :delegate
				end
			RUBY
			"rolled_back_parent_footer.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleRolledBackParent
					def footer = footer_element { "footer" }

					private def footer_element(&) = p(&)
				end
			RUBY
			"rolled_back_sibling.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRolledBackSibling < LifecycleRolledBackParent
					def view_template = heading
				end
			RUBY
		) do
			assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleRolledBackChild) }
			refute compiled_method?(LifecycleRolledBackParent, :heading)

			Phlex::Compiler.compile(LifecycleRolledBackSibling)
			assert Phlex::Compiler.compiled?(LifecycleRolledBackParent)
			assert LifecycleRolledBackParent.instance_variable_get(:@__phlex_inlined__).include?(:h1)
		end
	end

	test "a method_added that raises while rolling back doesn't stop the rollback" do
		with_component_files(
			"raising_hook_first.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleRaisingHookParent < Phlex::HTML
				end

				class LifecycleRaisingHook < LifecycleRaisingHookParent
					def self.method_added(name)
						super
						raise "hook" if @loaded && instance_method(name).source_location[0].end_with?("raising_hook_first.rb")
					end

					def view_template = div { heading }

					def heading = h1 { "first" }
				end
			RUBY
			"raising_hook_second.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRaisingHook
					ruby2_keywords def delegate(*args) = plain(*args)
					private :delegate

					@loaded = true
				end
			RUBY
		) do
			error = assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleRaisingHook) }
			assert error.message.include?("ruby2_keywords")
			refute compiled_method?(LifecycleRaisingHook, :view_template)
			refute compiled_method?(LifecycleRaisingHook, :heading)
			assert_equal LifecycleRaisingHook.instance_variable_get(:@__phlex_inlined__), nil

			LifecycleRaisingHookParent.class_eval { def h1(**, &) = plain("parent h1") }
			without_lazy_compilation { assert_equal LifecycleRaisingHook.new.call, "<div>parent h1</div>" }
		end
	end

	test "a rollback keeps an inherited method the component only made private following its parent" do
		with_component_files(
			"revisibilised.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleRevisibilisedParent < Phlex::HTML
					def helper = h1 { "parent" }
				end

				class LifecycleRevisibilised < LifecycleRevisibilisedParent
					private :helper

					def view_template = div { helper }
				end
			RUBY
			"revisibilised_failing.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleRevisibilised
					ruby2_keywords def delegate(*args) = plain(*args)
					private :delegate
				end
			RUBY
			"revisibilised_uncompiled.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRevisibilisedUncompiledParent < Phlex::HTML
					def helper = h1 { "parent" }
				end

				class LifecycleRevisibilisedUncompiled < LifecycleRevisibilisedUncompiledParent
					private :helper

					def view_template = div { helper }
				end
			RUBY
		) do
			assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleRevisibilised) }

			# Whether the child follows the parent's redefinition is Ruby's to decide, so it's compared with a twin never compiled.
			LifecycleRevisibilisedParent.class_eval { def helper = h2 { "redefined" } }
			LifecycleRevisibilisedUncompiledParent.class_eval { def helper = h2 { "redefined" } }

			without_lazy_compilation do
				assert_equal LifecycleRevisibilised.new.call, LifecycleRevisibilisedUncompiled.new.call
			end
		end
	end

	test "a rollback keeps the record of what an earlier compile_file inlined" do
		with_component_files(
			"earlier_first.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleEarlierParent < Phlex::HTML
				end

				class LifecycleEarlier < LifecycleEarlierParent
					def view_template = div { "first" }
				end
			RUBY
			"earlier_second.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleEarlier
					ruby2_keywords def delegate(*args) = plain(*args)
					private :delegate
				end
			RUBY
		) do |(first, _second)|
			Phlex::Compiler.compile_file(first, components: [LifecycleEarlier])
			inlined = LifecycleEarlier.instance_variable_get(:@__phlex_inlined__)
			assert inlined.include?(:div)

			assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleEarlier) }
			assert compiled_method?(LifecycleEarlier, :view_template)
			assert_equal LifecycleEarlier.instance_variable_get(:@__phlex_inlined__), inlined
		end
	end

	test "a method_added that removes or freezes while rolling back leaves the compilation's error raised" do
		[:remove, :freeze].each do |meddle|
			name = "LifecycleMeddlingHook#{meddle.capitalize}"

			with_component_files(
				"#{meddle}_first.rb" => <<~RUBY,
					# frozen_string_literal: true
					class #{name} < Phlex::HTML
						def self.method_added(name)
							super
							return unless @loaded && instance_method(name).source_location[0].end_with?("#{meddle}_first.rb")

							#{(meddle == :remove) ? 'remove_method(name)' : 'freeze'}
							raise "hook"
						end

						def view_template = div { heading }

						def heading = h1 { "first" }
					end
				RUBY
				"#{meddle}_second.rb" => <<~RUBY
					# frozen_string_literal: true
					class #{name}
						ruby2_keywords def delegate(*args) = plain(*args)
						private :delegate

						@loaded = true
					end
				RUBY
			) do
				component = Object.const_get(name)
				error = assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(component) }
				assert error.message.include?("ruby2_keywords")

				if meddle == :remove
					assert_equal component.public_instance_methods(false), []
				else
					assert component.frozen?
					assert component.instance_variable_get(:@__phlex_inlined__).include?(:h1)
				end
			end
		end
	end

	test "a rollback puts back a method reloaded while the compilation ran" do
		with_component_files(
			"reloading_parent.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleReloadingParent < Phlex::HTML
					singleton_class.attr_accessor :reloaded

					def heading = h1 { "parent" }
				end
			RUBY
			"reloading_parent_failing.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleReloadingParent
					ruby2_keywords def delegate(*args) = plain(*args)
					private :delegate
				end
			RUBY
			"reloading_child.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleReloadingChild < LifecycleReloadingParent
					def self.method_added(name)
						super
						return if @reloading || !instance_method(name).source_location[0].include?("(compiled")

						@reloading = true
						load File.join(__dir__, "reloading_parent.rb")
						LifecycleReloadingParent.reloaded = LifecycleReloadingParent.instance_method(:heading)
					end

					def view_template = div { heading }
				end
			RUBY
		) do
			assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleReloadingChild) }
			assert Phlex::Compiler.compiled?(LifecycleReloadingChild)
			refute Phlex::Compiler.compiled?(LifecycleReloadingParent)
			assert_equal LifecycleReloadingParent.instance_method(:heading), LifecycleReloadingParent.reloaded
		end
	end

	test "a rollback keeps only the last failed attempt's source maps" do
		with_component_files(
			"retried_first.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleRetried < Phlex::HTML
					def view_template = div { "first" }
				end
			RUBY
			"retried_second.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRetried
					ruby2_keywords def delegate(*args) = plain(*args)
					private :delegate
				end
			RUBY
		) do |(first, _second)|
			maps = -> { Phlex.__compiled_source_maps__.count { |_path, generation| generation.path == first } }

			assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleRetried) }
			# Kept for a render still running a method the rollback replaced.
			assert_equal maps.(), 1

			2.times do
				assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleRetried) }
			end

			assert maps.() <= 1
			refute Phlex::Compiler::GENERATION_COMPONENTS.any? { |_path, owners| owners.key?(LifecycleRetried) }
		end
	end

	test "a class frozen while its file is evaluated keeps the record of what it inlined" do
		with_component_files(
			"frozen_midway.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleFrozenMidwayParent < Phlex::HTML
				end

				class LifecycleFrozenMidway < LifecycleFrozenMidwayParent
					def self.method_added(name)
						super
						return unless instance_method(name).source_location[0].include?("(compiled")

						freeze
						raise "hook"
					end

					def view_template = div { "first" }
				end
			RUBY
		) do
			assert_raises(RuntimeError) { Phlex::Compiler.compile(LifecycleFrozenMidway) }
			assert LifecycleFrozenMidway.frozen?
			assert compiled_method?(LifecycleFrozenMidway, :view_template)
			assert LifecycleFrozenMidway.instance_variable_get(:@__phlex_inlined__).include?(:div)

			assert_raises(Phlex::Compiler::Error) do
				LifecycleFrozenMidwayParent.class_eval { def div(**, &) = plain("parent div") }
			end
		end
	end

	test "compiling a class whose first render failed clears the failure" do
		with_component_files(
			"failed_then_compiled.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleFailedThenCompiled < Phlex::HTML
					def view_template = div { "works" }
				end
			RUBY
		) do
			Sabotage.active = true
			with_lazy_compilation(on_failure: -> (_component, _error) {}) do
				assert_equal LifecycleFailedThenCompiled.new.call, "<div>works</div>"
			ensure
				Sabotage.active = false
			end
			assert Phlex::Compiler::FAILURES.key?(LifecycleFailedThenCompiled)

			Phlex::Compiler.compile(LifecycleFailedThenCompiled)
			assert compiled_method?(LifecycleFailedThenCompiled, :view_template)
			refute Phlex::Compiler::FAILURES.key?(LifecycleFailedThenCompiled)
			assert_equal Phlex::Compiler.explain(LifecycleFailedThenCompiled), []
		end
	end

	test "a rollback keeps a visibility changed while the compilation ran" do
		with_component_files(
			"revisibled_first.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleRevisibled < Phlex::HTML
					def view_template = div { "first" }
				end
			RUBY
			"revisibled_second.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRevisibled
					private def footer = p { "footer" }
				end
			RUBY
		) do
			compiling = 0
			Pause.gate = -> {
				next unless (compiling += 1) == 2

				LifecycleRevisibled.__send__(:protected, :view_template)
				Sabotage.active = true
			}

			assert_raises(RuntimeError) { Phlex::Compiler.compile(LifecycleRevisibled) }
			refute compiled_method?(LifecycleRevisibled, :view_template)
			assert LifecycleRevisibled.protected_method_defined?(:view_template)
		ensure
			Pause.gate = nil
			Sabotage.active = false
		end
	end

	test "compiling a subclass compiles the ancestors its first render left alone" do
		with_component_files(
			"left_alone_parent.rb" => <<~RUBY,
				# frozen_string_literal: true
				class LifecycleLeftAloneParent < Phlex::HTML
					compile false

					def heading = h1 { "parent" }
				end
			RUBY
			"left_alone_child.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleLeftAloneChild < LifecycleLeftAloneParent
					compile true

					def view_template = div { heading }
				end
			RUBY
		) do
			with_lazy_compilation { assert_equal LifecycleLeftAloneChild.new.call, "<div><h1>parent</h1></div>" }
			assert compiled_method?(LifecycleLeftAloneChild, :view_template)
			refute compiled_method?(LifecycleLeftAloneParent, :heading)

			Phlex::Compiler.compile(LifecycleLeftAloneChild)
			assert compiled_method?(LifecycleLeftAloneParent, :heading)
			assert Phlex::Compiler.compiled?(LifecycleLeftAloneParent)
			assert_equal LifecycleLeftAloneChild.new.call, "<div><h1>parent</h1></div>"
		end
	end

	test "the compiler doesn't keep unloaded components alive when nothing forgets them" do
		skip "Needs a precise garbage collector" unless RUBY_ENGINE == "ruby"

		Dir.mktmpdir do |dir|
			path = File.join(dir, "collected.rb")
			File.write(path, <<~RUBY)
				# frozen_string_literal: true
				class LifecycleCollected < Phlex::HTML
					def view_template = div { "collected" }
				end
			RUBY

			references = 10.times.map do
				load path
				Phlex::Compiler.compile(LifecycleCollected)
				reference = WeakRef.new(LifecycleCollected)
				Object.__send__(:remove_const, :LifecycleCollected)
				reference
			end

			GC.start(full_mark: true, immediate_sweep: true)

			assert references.count(&:weakref_alive?) < 10
		end
	end

	test "the compiler doesn't keep forgotten components alive while their parent stays loaded" do
		skip "Needs a precise garbage collector" unless RUBY_ENGINE == "ruby"

		Dir.mktmpdir do |dir|
			parent_path = File.join(dir, "kept_parent.rb")
			File.write(parent_path, <<~RUBY)
				# frozen_string_literal: true
				class LifecycleKeptParent < Phlex::HTML
					def view_template = div { "parent" }
				end
			RUBY

			child_path = File.join(dir, "forgotten_child.rb")
			File.write(child_path, <<~RUBY)
				# frozen_string_literal: true
				class LifecycleForgottenChild < LifecycleKeptParent
					def view_template = span { "child" }
				end
			RUBY

			load parent_path
			Phlex::Compiler.compile(LifecycleKeptParent)

			unloaded = -> (compile:) do
				10.times.map do
					load child_path
					child = LifecycleForgottenChild
					Phlex::Compiler.compile(child) if compile
					Object.__send__(:remove_const, :LifecycleForgottenChild)
					Phlex::Compiler.forget(child) if compile
					WeakRef.new(child)
				end
			end

			# Subclasses the compiler never saw show what this process can collect at all.
			untouched = unloaded.(compile: false)
			forgotten = unloaded.(compile: true)

			GC.start(full_mark: true, immediate_sweep: true)

			assert forgotten.count(&:weakref_alive?) < 10 || untouched.all?(&:weakref_alive?)
		end
	end

	# A JIT leaves stale references on the stack, so this needs one to fail.
	test "forgotten components don't pile up under YJIT while their parent stays loaded" do
		skip "Needs YJIT" unless defined?(RubyVM::YJIT)

		Dir.mktmpdir do |dir|
			File.write(File.join(dir, "piled_parent.rb"), <<~RUBY)
				# frozen_string_literal: true
				class LifecyclePiledParent < Phlex::HTML
					def view_template = div { "parent" }
				end
			RUBY

			File.write(File.join(dir, "piled_child.rb"), <<~RUBY)
				# frozen_string_literal: true
				class LifecyclePiledChild < LifecyclePiledParent
					def view_template = span { "child" }
				end
			RUBY

			script = File.join(dir, "reload.rb")
			File.write(script, <<~RUBY)
				# frozen_string_literal: true
				require "phlex"
				require "weakref"

				load File.join(__dir__, "piled_parent.rb")
				LifecyclePiledParent.new.call
				references = []

				reload = -> do
					load File.join(__dir__, "piled_child.rb")
					child = LifecyclePiledChild
					40.times { child.new.call }
					Object.__send__(:remove_const, :LifecyclePiledChild)
					Phlex::Compiler.forget(child)
					references << WeakRef.new(child)
				end

				reload.call while references.size < 200
				2.times { GC.start(full_mark: true, immediate_sweep: true) }
				puts references.count(&:weakref_alive?)
			RUBY

			output = IO.popen([RbConfig.ruby, "--yjit", "-I", File.expand_path("../../lib", __dir__), script], err: [:child, :out], &:read)
			assert Integer(output.lines.last) < 100
		end
	end

	# Pauses a thread that sets :lifecycle_install_gate just before compiled methods are installed.
	module InstallPause
		def without_redefinition_warnings(&)
			Thread.current[:lifecycle_install_gate]&.call
			result = super
			Thread.current[:lifecycle_installed_gate]&.call
			result
		end
	end

	Phlex::Compiler.singleton_class.prepend(InstallPause)

	test "a subclass defined while its parent compiles sees its override honoured" do
		Dir.mktmpdir do |dir|
			parent_path = File.join(dir, "race_parent.rb")
			child_path = File.join(dir, "race_child.rb")
			File.write(parent_path, <<~RUBY)
				# frozen_string_literal: true
				class LifecycleRaceParent < Phlex::HTML
					def view_template = div { "x" }
				end
			RUBY
			File.write(child_path, <<~RUBY)
				# frozen_string_literal: true
				class LifecycleRaceChild < LifecycleRaceParent
					def div(**, &) = super(class: "child", **, &)
				end
			RUBY
			load parent_path

			paused = Queue.new
			resume = Queue.new
			compiling = Thread.new do
				Thread.current[:lifecycle_install_gate] = -> {
					Thread.current[:lifecycle_install_gate] = nil
					paused << true
					resume.pop
				}
				Phlex::Compiler.compile(LifecycleRaceParent)
			end

			compiling.join unless paused.pop(timeout: 5)
			defining = Thread.new { load child_path }
			Thread.pass until defining.stop?
			resume << true
			compiling.join
			defining.join

			assert_equal LifecycleRaceChild.new.call, %(<div class="child">x</div>)
		end
	end

	test "source waits for a compilation restoring visibility" do
		with_component_files(
			"race_source.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRaceSource < Phlex::HTML
					def view_template = header

					private

					def header = h1 { "x" }
				end
			RUBY
		) do
			paused = Queue.new
			resume = Queue.new
			compiling = Thread.new do
				Thread.current[:lifecycle_installed_gate] = -> {
					Thread.current[:lifecycle_installed_gate] = nil
					paused << true
					resume.pop
				}
				Phlex::Compiler.compile(LifecycleRaceSource)
			end

			compiling.join unless paused.pop(timeout: 5)
			reading = Thread.new { Phlex::Compiler.source(LifecycleRaceSource) }
			Thread.pass until !reading.alive? || reading.backtrace&.first&.include?("synchronize")
			resume << true
			compiling.join

			assert reading.value.include?("private(:header)")
		end
	end

	test "source waits for a direct compile_file restoring visibility" do
		with_component_files(
			"race_file_source.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRaceFileSource < Phlex::HTML
					def view_template = header

					private

					def header = h1 { "x" }
				end
			RUBY
		) do |(path)|
			paused = Queue.new
			resume = Queue.new
			compiling = Thread.new do
				Thread.current[:lifecycle_installed_gate] = -> {
					Thread.current[:lifecycle_installed_gate] = nil
					paused << true
					resume.pop
				}
				Phlex::Compiler.compile_file(path, components: [LifecycleRaceFileSource])
			end

			compiling.join unless paused.pop(timeout: 5)
			reading = Thread.new { Phlex::Compiler.source(LifecycleRaceFileSource) }
			Thread.pass until !reading.alive? || reading.backtrace&.first&.include?("synchronize")
			resume << true
			compiling.join

			assert reading.value.include?("private(:header)")
		end
	end

	test "a component defined in a block renders beside a compiled one in the same file" do
		with_component_files(
			"block_defined.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleStatement < Phlex::HTML
					def view_template = div { "statement" }
				end

				LifecycleBlockDefined = Class.new(Phlex::HTML) { def view_template = span { "block" } }
			RUBY
		) do
			with_lazy_compilation do
				assert_equal LifecycleStatement.new.call, "<div>statement</div>"
				assert_equal LifecycleBlockDefined.new.call, "<span>block</span>"
				assert compiled_method?(LifecycleStatement, :view_template)
			end
		end
	end

	test "a render with the compiler disabled still waits for a recompilation" do
		with_component_files(
			"disabled_race.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleDisabledRaceParent < Phlex::HTML
				end

				class LifecycleDisabledRace < LifecycleDisabledRaceParent
					def view_template = div { "x" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleDisabledRace)

			without_lazy_compilation do
				paused = Queue.new
				resume = Queue.new
				redefining = Thread.new do
					Thread.current[:lifecycle_install_gate] = -> {
						Thread.current[:lifecycle_install_gate] = nil
						paused << true
						resume.pop
					}
					LifecycleDisabledRaceParent.class_eval { def div(**, &) = super(class: "redefined", &) }
				end

				redefining.join unless paused.pop(timeout: 5)
				rendering = Thread.new { LifecycleDisabledRace.new.call }
				wait_until_blocked(rendering)
				waited = rendering.alive?
				resume << true
				redefining.join

				assert waited
				assert_equal rendering.value, %(<div class="redefined">x</div>)
			end
		end
	end

	test "a class overriding visibility and ancestry reflection keeps its methods and recompiles" do
		with_component_files(
			"reflective_visibility.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleReflectiveVisibility < Phlex::HTML
					def self.private_method_defined?(*) = true
					def self.ancestors = []

					def view_template = div { "x" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleReflectiveVisibility)
			assert LifecycleReflectiveVisibility.public_method_defined?(:view_template)

			LifecycleReflectiveVisibility.class_eval { def div(**, &) = super(class: "redefined", &) }
			assert_equal LifecycleReflectiveVisibility.new.call, %(<div class="redefined">x</div>)
		end
	end

	test "a class overriding instance variable reflection doesn't change its compile setting" do
		component = Class.new(Phlex::HTML) do
			compile false

			def self.instance_variable_defined?(*) = false
			def self.instance_variable_get(*) = true
		end

		refute component.compile?
	end

	test "a class overriding instance variable reflection is still compiled on its first render" do
		with_component_files(
			"reflective.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleReflective < Phlex::HTML
					def self.instance_variable_get(*) = true
					def self.instance_variable_set(*) = nil
					def self.instance_variable_defined?(*) = false

					def view_template = div { "reflective" }
				end
			RUBY
		) do
			with_lazy_compilation do
				assert_equal LifecycleReflective.new.call, "<div>reflective</div>"
				assert compiled_method?(LifecycleReflective, :view_template)
				assert Phlex::Compiler.compiled?(LifecycleReflective)
			end
		end
	end

	test "a component defining its own class method still compiles on its first render" do
		with_component_files(
			"classy.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleClassy < Phlex::HTML
					def view_template = div { "classy" }

					def class = "card"
				end
			RUBY
		) do
			with_lazy_compilation do
				assert_equal LifecycleClassy.new.call, "<div>classy</div>"
				assert compiled_method?(LifecycleClassy, :view_template)
			end
		end
	end

	test "a class overriding frozen? still compiles on its first render" do
		with_component_files(
			"chilly.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleChilly < Phlex::HTML
					def self.frozen? = raise("not Ruby's")

					def view_template = div { "chilly" }
				end
			RUBY
		) do
			with_lazy_compilation do
				assert_equal LifecycleChilly.new.call, "<div>chilly</div>"
				assert compiled_method?(LifecycleChilly, :view_template)
			end
		end
	end

	test "freezing a class that overrides frozen? still restores its original methods" do
		with_component_files(
			"thawed.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleThawedParent < Phlex::HTML
				end

				class LifecycleThawed < LifecycleThawedParent
					def self.frozen? = true

					def view_template = div { "thawed" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleThawed)
			LifecycleThawed.freeze

			LifecycleThawedParent.class_eval { def div(**, &) = super(class: "redefined", &) }
			assert_equal LifecycleThawed.new.call, %(<div class="redefined">thawed</div>)
		end
	end

	test "a class overriding method reflection still compiles as it's defined" do
		with_component_files(
			"secretive_methods.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSecretiveMethods < Phlex::HTML
					def self.ancestors = []
					def self.instance_methods(*) = []
					def self.method_defined?(*) = raise("not Ruby's")

					def view_template = div { "secretive" }
				end
			RUBY
		) do
			with_lazy_compilation do
				assert_equal LifecycleSecretiveMethods.new.call, "<div>secretive</div>"
				assert compiled_method?(LifecycleSecretiveMethods, :view_template)
			end
		end
	end

	test "a namespace overriding constant reflection doesn't hide a loaded component" do
		with_component_files(
			"namespaced.rb" => <<~RUBY
				# frozen_string_literal: true
				module LifecycleSecretive
					def self.const_defined?(*) = false
					def self.autoload?(*) = "elsewhere"
					def self.const_get(*) = nil

					class Hidden < Phlex::HTML
						def view_template = div { "hidden" }
					end
				end
			RUBY
		) do
			component = LifecycleSecretive::Hidden

			error = assert_raises(ArgumentError) { Phlex::Compiler.forget(component) }
			assert_equal error.message, "Can't forget LifecycleSecretive::Hidden because it's still loaded."
		end
	end

	test "a component defining its own compile? still compiles as its setting says" do
		with_component_files(
			"own_compile.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleOwnCompile < Phlex::HTML
					def self.compile? = raise("not Phlex's")

					def view_template = div { "own" }
				end
			RUBY
		) do
			with_lazy_compilation { assert_equal LifecycleOwnCompile.new.call, "<div>own</div>" }

			assert compiled_method?(LifecycleOwnCompile, :view_template)
		end
	end

	test "a live component can't be forgotten" do
		with_component_files(
			"remembered.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRemembered < Phlex::HTML
					def view_template = div { "x" }
				end

				class LifecycleRememberedToo < Phlex::HTML
					def view_template = div { "y" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleRemembered)

			error = assert_raises(ArgumentError) { Phlex::Compiler.forget(LifecycleRemembered) }
			assert_equal error.message, "Can't forget LifecycleRemembered because it's still loaded."

			error = assert_raises(ArgumentError) { Phlex::Compiler.forget(LifecycleRemembered, LifecycleRememberedToo) }
			assert_equal error.message, "Can't forget LifecycleRemembered, LifecycleRememberedToo because they're still loaded."
		end
	end

	def assert_settled(component)
		assert_equal component.__phlex_settled__, Phlex.__settling_epoch__
	end

	test "a component that rendered while the compiler was disabled compiles once it's enabled" do
		with_component_files(
			"disabled_first.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleDisabledFirst < Phlex::HTML
					def view_template = div { "disabled first" }
				end
			RUBY
		) do
			without_lazy_compilation do
				LifecycleDisabledFirst.call
				assert_settled LifecycleDisabledFirst
				refute Phlex::Compiler.compiled?(LifecycleDisabledFirst)
			end

			with_lazy_compilation do
				assert_equal LifecycleDisabledFirst.call, "<div>disabled first</div>"
				assert Phlex::Compiler.compiled?(LifecycleDisabledFirst)
			end
		end
	end

	test "a component that rendered while an ancestor said compile false compiles once it says true" do
		with_component_files(
			"changes_setting.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleChangesSetting < Phlex::HTML
					compile false
				end

				class LifecycleInheritsSetting < LifecycleChangesSetting
					def view_template = div { "inherits" }
				end
			RUBY
		) do
			with_lazy_compilation do
				LifecycleInheritsSetting.call
				assert_settled LifecycleInheritsSetting

				LifecycleChangesSetting.compile true
				assert_equal LifecycleInheritsSetting.call, "<div>inherits</div>"
				assert Phlex::Compiler.compiled?(LifecycleInheritsSetting)
			end
		end
	end

	test "a class settled while something else changes the epoch asks again" do
		component = Class.new(Phlex::HTML) { compile false }
		epoch = Phlex.__settling_epoch__

		with_lazy_compilation do
			Phlex::Compiler.settle(component, epoch)
			Phlex.__unsettle__
			refute_equal component.__phlex_settled__, Phlex.__settling_epoch__
		end
	end

	test "a frozen class that never settled still renders" do
		with_component_files(
			"frozen_unsettled.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleFrozenUnsettled < Phlex::HTML
					def view_template = div { "frozen" }
				end
			RUBY
		) do
			LifecycleFrozenUnsettled.freeze

			with_lazy_compilation do
				2.times { assert_equal LifecycleFrozenUnsettled.call, "<div>frozen</div>" }
				assert_equal LifecycleFrozenUnsettled.__phlex_settled__, nil
			end
		end
	end

	test "a component overriding class compiles the class it is" do
		with_component_files(
			"overrides_class.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleOverridesClass < Phlex::HTML
					def initialize(class:) = @class = binding.local_variable_get(:class)
					attr_reader :class
					def view_template = div(class: @class) { "x" }
				end
			RUBY
		) do
			with_lazy_compilation do
				2.times { assert_equal LifecycleOverridesClass.new(class: "a").call, %(<div class="a">x</div>) }
				assert Phlex::Compiler.compiled?(LifecycleOverridesClass)
				assert_settled LifecycleOverridesClass
			end
		end
	end

	KIT_FILE = {
		"kit_page.rb" => <<~RUBY,
			# frozen_string_literal: true
			module LifecycleKit
				extend Phlex::Kit

				class Card < Phlex::HTML
					def view_template = hr
				end
			end

			class LifecycleKitPage < Phlex::HTML
				include LifecycleKit

				def view_template = Card()
			end
		RUBY
	}.freeze

	def with_kit
		with_component_files(KIT_FILE) do
			Phlex::Compiler.compile(LifecycleKitPage)
			assert_equal LifecycleKitPage.call, "<hr>"
			yield
		ensure
			[:LifecycleKit, :LifecycleKitPage].each { |name| Object.__send__(:remove_const, name) }
		end
	end

	test "a compiled kit call still reaches a component made private after compiling" do
		with_kit do
			LifecycleKit.__send__(:private_constant, :Card)
			assert_equal LifecycleKitPage.call, "<hr>"

			Object.__send__(:private_constant, :LifecycleKit)
			assert_equal LifecycleKitPage.call, "<hr>"
		end
	end

	test "a compiled kit call loads a component that's now private and autoloaded" do
		with_kit do
			Dir.mktmpdir do |dir|
				path = File.join(dir, "card.rb")
				File.write(path, "module LifecycleKit\n\tclass Card < Phlex::HTML\n\t\tdef view_template = br\n\tend\nend\n")
				LifecycleKit.__send__(:remove_const, :Card)
				LifecycleKit.autoload(:Card, path)
				LifecycleKit.__send__(:private_constant, :Card)

				assert_equal LifecycleKitPage.call, "<br>"
			end
		end
	end

	test "a kit with a const_missing of its own is looked up as its method does" do
		with_kit do
			LifecycleKit.define_singleton_method(:const_missing) { |name| raise "missing #{name}" }
			Phlex::Compiler.recompile(LifecycleKitPage)
			LifecycleKit.__send__(:private_constant, :Card)
			assert_equal LifecycleKitPage.call, "<hr>"
		end
	end

	if defined?(::Ractor)
		test "a compiled kit call reaches a private component, and names a missing one, in another Ractor" do
			with_kit do
				experimental = Warning[:experimental]
				Warning[:experimental] = false
				in_ractor = -> {
					ractor = Ractor.new do
						LifecycleKitPage.call
					rescue Exception => e
						e.message
					end
					ractor.respond_to?(:value) ? ractor.value : ractor.take
				}

				LifecycleKit.__send__(:private_constant, :Card)
				assert_equal in_ractor.call, "<hr>"

				LifecycleKit.__send__(:remove_const, :Card)
				assert_equal in_ractor.call, "uninitialized constant LifecycleKit::Card"
			ensure
				Warning[:experimental] = experimental
			end
		end
	end

	test "the compiler can be turned off in a signal handler" do
		without_lazy_compilation do
			previous = trap("USR2") { Phlex::Compiler.disable! }
			epoch = Phlex.__settling_epoch__
			Process.kill("USR2", Process.pid)
			sleep 0.01 while epoch.equal?(Phlex.__settling_epoch__)
			refute Phlex::Compiler.enabled?
		ensure
			trap("USR2", previous || "DEFAULT")
		end
	end

	test "a compiled kit call finds a component replaced after compiling, and raises once it's gone" do
		with_kit do
			LifecycleKit.__send__(:remove_const, :Card)
			error = assert_raises(NameError) { LifecycleKitPage.call }
			assert_equal error.message, "uninitialized constant LifecycleKit::Card"
			assert_equal error.cause, nil

			LifecycleKit.const_set(:Card, Class.new(Phlex::HTML) { def view_template = br })
			assert_equal LifecycleKitPage.call, "<br>"
		end
	end

	test "a kit component whose file raises a NameError as a compiled kit call autoloads it is loaded once" do
		with_kit do
			LifecycleKit.__send__(:remove_const, :Card)

			Dir.mktmpdir do |dir|
				path = File.join(dir, "card.rb")
				File.write(path, "LifecycleKit::LOADS << 1\nLifecycleKitUndefined\n")
				LifecycleKit.const_set(:LOADS, [])
				LifecycleKit.autoload(:Card, path)

				error = assert_raises(NameError) { LifecycleKitPage.call }
				assert_equal error.name, :LifecycleKitUndefined
				assert_equal LifecycleKit::LOADS, [1]
			end
		end
	end

	test "a component compiles on its first render unless its class or an ancestor says compile false" do
		with_component_files(
			"settings.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleDefault < Phlex::HTML
					def view_template = div { "default" }
				end

				class LifecycleOptedOut < Phlex::HTML
					compile false

					def view_template = div { "opted out" }
				end

				class LifecycleInheritsOptOut < LifecycleOptedOut
					def view_template = div { "inherits" }
				end

				class LifecycleOptsBackIn < LifecycleOptedOut
					compile true

					def view_template = div { "back in" }
				end
			RUBY
		) do
			assert LifecycleDefault.compile?
			refute LifecycleOptedOut.compile?
			refute LifecycleInheritsOptOut.compile?
			assert LifecycleOptsBackIn.compile?

			with_lazy_compilation do
				assert_equal LifecycleDefault.call, "<div>default</div>"
				assert_equal LifecycleOptedOut.call, "<div>opted out</div>"
				assert_equal LifecycleInheritsOptOut.call, "<div>inherits</div>"
				assert_equal LifecycleOptsBackIn.call, "<div>back in</div>"
			end

			assert compiled_method?(LifecycleDefault, :view_template)
			refute compiled_method?(LifecycleOptedOut, :view_template)
			refute compiled_method?(LifecycleInheritsOptOut, :view_template)
			assert compiled_method?(LifecycleOptsBackIn, :view_template)
		end
	end

	test "compile only takes true or false" do
		error = assert_raises(Phlex::ArgumentError) { Class.new(Phlex::HTML) { compile :yes } }
		assert_equal error.message, "Expected compile to be true or false, got :yes."
	end

	test "disabling the compiler stops components compiling on first render, whatever they say" do
		with_component_files(
			"disabled.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleDisabled < Phlex::HTML
					compile true

					def view_template = div { "disabled" }
				end
			RUBY
		) do
			with_lazy_compilation do
				assert_equal Phlex::Compiler.enabled?, true
				Phlex::Compiler.disable!
				assert_equal Phlex::Compiler.enabled?, false
				assert_equal LifecycleDisabled.call, "<div>disabled</div>"
				Phlex::Compiler.precompile(LifecycleDisabled)
			end

			refute compiled_method?(LifecycleDisabled, :view_template)
		end
	end

	test "source returns the Ruby a component compiles to, without compiling it" do
		with_component_files(
			"source.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSource < Phlex::HTML
					def view_template = div(class: "card") { "source" }

					def helper = "not compiled"

					private def item = span { "item" }
				end
			RUBY
		) do |(path)|
			source = Phlex::Compiler.source(LifecycleSource)

			refute compiled_method?(LifecycleSource, :view_template)
			assert source.start_with?("# -*- coding: UTF-8; frozen_string_literal: true -*-\n# #{path}\n")
			assert source.include?("private(:item)\n")
			assert source.include?("class LifecycleSource")
			assert source.include?("def view_template")
			assert source.include?(%(<div class="card">source</div>))
			refute source.include?("def helper")

			Phlex::Compiler.compile(LifecycleSource)
			assert_equal Phlex::Compiler.source(LifecycleSource), source
		end
	end

	test "source declares visibility inside the class, so it evaluates for a private constant" do
		with_component_files(
			"private_constant.rb" => <<~RUBY
				# frozen_string_literal: true
				module LifecycleSourceNamespace
					class Hidden < Phlex::HTML
						def view_template = item

						private def item = span { "hidden" }
					end

					private_constant :Hidden

					def self.render = Hidden.new.call
				end
			RUBY
		) do
			component = LifecycleSourceNamespace.const_get(:Hidden)
			source = Phlex::Compiler.source(component)

			eval(source, TOPLEVEL_BINDING.dup, "(source)", 1)

			assert component.private_method_defined?(:item)
			assert_equal LifecycleSourceNamespace.render, "<span>hidden</span>"
		end
	end

	test "source is empty when nothing would be compiled" do
		with_component_files(
			"nothing.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleNothingToSource < Phlex::HTML
					def label = "plain Ruby"
				end
			RUBY
		) do
			assert_equal Phlex::Compiler.source(LifecycleNothingToSource), ""
		end
	end

	test "a frozen component renders without waiting for another component compiling" do
		with_component_files(
			"frozen.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleFrozen < Phlex::HTML
					def view_template = div { "frozen" }
				end
			RUBY
		) do
			LifecycleFrozen.freeze

			with_lazy_compilation do
				locked = Queue.new
				release = Queue.new
				compiling = Thread.new do
					Phlex::Compiler::MUTEX.synchronize do
						locked << true
						release.pop
					end
				end
				locked.pop

				render = Thread.new { LifecycleFrozen.call }
				finished = render.join(2)
				release << true

				assert finished
				assert_equal render.value, "<div>frozen</div>"
				compiling.join
			ensure
				release&.<< true
			end
		end
	end

	test "a component that says compile false waits for a recompilation of the methods it inherits" do
		with_component_files(
			"inherits.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRecompiledParent < Phlex::HTML
					def view_template = div { "inherited" }
				end

				class LifecycleUncompiledChild < LifecycleRecompiledParent
					compile false
				end
			RUBY
		) do
			with_lazy_compilation do
				Phlex::Compiler.compile(LifecycleRecompiledParent)
				LifecycleUncompiledChild.call
				assert_settled LifecycleUncompiledChild

				locked = Queue.new
				release = Queue.new
				Pause.gate = -> {
					Pause.gate = nil
					locked << true
					release.pop
				}
				recompiling = Thread.new { Phlex::Compiler.recompile(LifecycleRecompiledParent) }
				locked.pop

				render = Thread.new { LifecycleUncompiledChild.call }
				deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
				Thread.pass until render.status == "sleep" || !render.alive? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

				assert render.alive?
				release << true
				assert_equal render.value, "<div>inherited</div>"
				recompiling.join
			ensure
				Pause.gate = nil
				release&.<< true
			end
		end
	end

	test "a class overriding superclass still reads its inherited compile setting" do
		component = Class.new(Phlex::HTML) do
			compile false

			def self.superclass = nil
		end

		child = Class.new(component) do
			def self.superclass = self
		end

		refute child.compile?
	end

	test "super from an override of an element is compiled as the element" do
		with_component_files(
			"super.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSuper < Phlex::HTML
					def view_template = h1(id: "title") { yielded_by_element? ? "element" : "compiled" }

					def h1(**attrs, &)
						super(**mix(attrs, class: "font-bold"), &)
					end

					def yielded_by_element? = caller_locations.any? { |location| location.path == Phlex::Compiler::Environment::ELEMENTS_SOURCE_PATH }
				end
			RUBY
		) do
			without_lazy_compilation { assert_equal LifecycleSuper.new.call, %(<h1 id="title" class="font-bold">element</h1>) }

			Phlex::Compiler.compile(LifecycleSuper)
			assert compiled_method?(LifecycleSuper, :h1)
			assert_equal LifecycleSuper.instance_variable_get(:@__phlex_inlined_super__), Set[:h1]
			assert_equal LifecycleSuper.new.call, %(<h1 id="title" class="font-bold">compiled</h1>)
		end
	end

	test "a module mixed in under an override whose super was compiled takes effect" do
		with_component_files(
			"super_included.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSuperIncluded < Phlex::HTML
					def view_template = h1 { "Hello" }
					def h1(**, &) = super
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleSuperIncluded)
			assert_equal LifecycleSuperIncluded.new.call, "<h1>Hello</h1>"

			LifecycleSuperIncluded.include(Module.new { def h1(**, &) = plain("included h1") })
			assert_equal LifecycleSuperIncluded.new.call, "included h1"
		end
	end

	test "overriding an element whose super was compiled, on an instance or a subclass, leaves the compiled override alone" do
		with_component_files(
			"super_overridden.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSuperOverridden < Phlex::HTML
					def view_template = h1 { "Hello" }
					def h1(**, &) = super(class: "x", &)
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleSuperOverridden)
			location = LifecycleSuperOverridden.instance_method(:h1).source_location

			instance = LifecycleSuperOverridden.new
			instance.define_singleton_method(:h1) { |**, &block| span { super(&block) } }
			assert_equal instance.call, %(<span><h1 class="x">Hello</h1></span>)

			Class.new(LifecycleSuperOverridden) { def h1(**, &) = plain("subclass") }
			assert_equal LifecycleSuperOverridden.instance_method(:h1).source_location, location
		end
	end

	test "a file edited since its class loaded isn't compiled from" do
		with_component_files(
			"edited.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleEdited < Phlex::HTML
					def view_template = div { "loaded" }
				end
			RUBY
		) do |(path)|
			File.write(path, File.read(path).sub("loaded", "edited"))

			error = assert_raises(Phlex::Compiler::Error) { Phlex::Compiler.compile(LifecycleEdited) }
			assert error.message.include?("has changed since it was loaded")
			refute compiled_method?(LifecycleEdited, :view_template)
			without_lazy_compilation { assert_equal LifecycleEdited.new.call, "<div>loaded</div>" }
		end
	end

	test "a file edited since its class loaded renders uncompiled on first render" do
		with_component_files(
			"edited_lazily.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleEditedLazily < Phlex::HTML
					def view_template = div { "loaded" }
				end
			RUBY
		) do |(path)|
			File.write(path, File.read(path).sub("loaded", "edited"))
			failures = []

			with_lazy_compilation(on_failure: -> (component, error) { failures << [component, error.class] }) do
				assert_equal LifecycleEditedLazily.new.call, "<div>loaded</div>"
				assert_equal LifecycleEditedLazily.new.call, "<div>loaded</div>"
			end

			refute compiled_method?(LifecycleEditedLazily, :view_template)
			assert_equal failures, [[LifecycleEditedLazily, Phlex::Compiler::Error]]
		end
	end

	test "a class reloaded from an edited file compiles from it" do
		with_component_files(
			"reloaded.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleReloaded < Phlex::HTML
					def view_template = div { "before" }
				end
			RUBY
		) do |(path)|
			original = LifecycleReloaded
			File.write(path, File.read(path).sub("before", "after"))
			Object.__send__(:remove_const, :LifecycleReloaded)
			load path
			reloaded = Object.const_get(:LifecycleReloaded)

			refute reloaded.equal?(original)
			Phlex::Compiler.compile(reloaded)
			assert compiled_method?(reloaded, :view_template)
			assert_equal reloaded.new.call, "<div>after</div>"
			Phlex::Compiler.forget(original)
		end
	end

	test "a compiled class loaded again from its edited file renders the edit" do
		with_component_files(
			"loaded_again.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleLoadedAgain < Phlex::HTML
					def view_template = div { "before" }
				end
			RUBY
		) do |(path)|
			Phlex::Compiler.compile(LifecycleLoadedAgain)
			File.write(path, File.read(path).sub("before", "after").sub("end", "def div(**, &) = super(class: \"x\", &)\nend"))
			load path

			assert_equal LifecycleLoadedAgain.new.call, %(<div class="x">after</div>)
		end
	end

	test "undefining an element a compiled class inlined makes it undefined" do
		with_component_files(
			"undefined.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleUndefined < Phlex::HTML
					def view_template = span { "x" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleUndefined)
			assert_equal LifecycleUndefined.new.call, "<span>x</span>"

			LifecycleUndefined.undef_method(:span)

			error = assert_raises(NoMethodError) { LifecycleUndefined.new.call }
			assert_equal error.name, :span
		end
	end

	test "removing an override a compiled class called inlines the element again" do
		with_component_files(
			"removed.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRemoved < Phlex::HTML
					def view_template = span { "x" }

					def span(**, &) = super(class: "a", &)
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleRemoved)
			assert_equal LifecycleRemoved.new.call, %(<span class="a">x</span>)
			refute LifecycleRemoved.instance_variable_get(:@__phlex_inlined__).include?(:span)

			LifecycleRemoved.remove_method(:span)

			assert_equal LifecycleRemoved.new.call, "<span>x</span>"
			assert LifecycleRemoved.instance_variable_get(:@__phlex_inlined__).include?(:span)
		end
	end

	test "including or prepending a module with a private override of an inlined element recompiles" do
		with_component_files(
			"private_overrides.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleIncluded < Phlex::HTML
					def view_template = span { "x" }
				end

				class LifecyclePrepended < Phlex::HTML
					def view_template = span { "x" }
				end
			RUBY
		) do
			override = Module.new do
				private def span(**, &) = plain("override")
			end

			Phlex::Compiler.compile(LifecycleIncluded)
			Phlex::Compiler.compile(LifecyclePrepended)

			LifecycleIncluded.include(override)
			LifecyclePrepended.prepend(override)

			assert_equal LifecycleIncluded.new.call, "override"
			assert_equal LifecyclePrepended.new.call, "override"
			assert LifecyclePrepended.ancestors.first.equal?(override)
		end
	end

	test "extending a compiled instance with a private override of an inlined element is refused" do
		with_component_files(
			"private_extension.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleExtended < Phlex::HTML
					def view_template = span { "x" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleExtended)

			assert_raises(Phlex::Compiler::Error) do
				LifecycleExtended.new.extend(Module.new { private def span(**, &) = plain("override") })
			end
		end
	end

	test "freezing a compiled class stops it inlining, and freezing it again does nothing" do
		with_component_files(
			"frozen_twice.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleFrozenTwice < Phlex::HTML
					def view_template = span { "x" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleFrozenTwice)
			assert LifecycleFrozenTwice.instance_variable_get(:@__phlex_inlined__).include?(:span)

			LifecycleFrozenTwice.freeze
			refute LifecycleFrozenTwice.instance_variable_get(:@__phlex_inlined__)&.include?(:span)

			refute_raises { LifecycleFrozenTwice.freeze }
			assert_equal LifecycleFrozenTwice.new.call, "<span>x</span>"
		end
	end

	test "a module that redefines an inlined element among other methods recompiles what inlined it" do
		with_component_files(
			"mixed_module.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleMixedModule < Phlex::HTML
					def view_template = span { "x" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleMixedModule)
			LifecycleMixedModule.include(Module.new { def helper_beside = nil; def span(**, &) = plain("included span") })

			assert_equal LifecycleMixedModule.new.call, "included span"
		end
	end

	test "redefining an element on a parent recompiles a subclass whose override's super was compiled" do
		with_component_files(
			"super_parent.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleSuperParent < Phlex::HTML
				end

				class LifecycleSuperChild < LifecycleSuperParent
					def view_template = h1 { "Hello" }
					def h1(**, &) = super
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleSuperChild)
			assert_equal LifecycleSuperChild.instance_variable_get(:@__phlex_inlined_super__), Set[:h1]

			LifecycleSuperParent.include(Module.new { def helper_beside = nil; def h1(**, &) = plain("parent h1") })
			assert_equal LifecycleSuperChild.new.call, "parent h1"
		end
	end

	test "a refused instance override names every method and every component that inlined them" do
		with_component_files(
			"refused.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleRefusedParent < Phlex::HTML
					def view_template = div { span { "parent" } }
				end

				class LifecycleRefusedChild < LifecycleRefusedParent
					def view_template = div { span { "child" } }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleRefusedParent)
			Phlex::Compiler.compile(LifecycleRefusedChild)

			error = assert_raises(Phlex::Compiler::Error) do
				LifecycleRefusedChild.new.extend(Module.new { def div(**, &) = nil; def span(**, &) = nil })
			end

			# The module's methods come in no particular order.
			names = error.message[/\A(.*) can't/, 1]
			assert_equal error.message, "#{names} can't be redefined on a single instance: LifecycleRefusedChild, LifecycleRefusedParent compiled it inline. Redefine it on the class, before compiling."
			assert_equal names.split(", ").sort, %w[div span]
		end
	end

	test "redefining what a class frozen past Phlex::SGML.freeze inlined is refused" do
		with_component_files(
			"frozen_raw.rb" => <<~RUBY
				# frozen_string_literal: true
				# Its own element, since the frozen classes refuse every later redefinition of what they inlined.
				class LifecycleFrozenRawBase < Phlex::HTML
					register_element :lifecycle_frozen_raw
				end

				class LifecycleFrozenRaw < LifecycleFrozenRawBase
					def view_template = lifecycle_frozen_raw { "x" }
				end

				class LifecycleFrozenRawSibling < LifecycleFrozenRawBase
					def view_template = lifecycle_frozen_raw { "y" }
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleFrozenRaw)
			Phlex::Compiler.compile(LifecycleFrozenRawSibling)
			Module.instance_method(:freeze).bind_call(LifecycleFrozenRaw)
			Module.instance_method(:freeze).bind_call(LifecycleFrozenRawSibling)

			error = assert_raises(Phlex::Compiler::Error) do
				LifecycleFrozenRawBase.include(Module.new { def helper_beside = nil; def lifecycle_frozen_raw(**, &) = nil })
			end

			# Neither the module's methods nor subclasses come in any particular order.
			names, frozen = error.message.match(/\A(.*) can't be redefined: (.*) compiled/).captures
			assert_equal error.message, "#{names} can't be redefined: #{frozen} compiled it inline and was frozen without Phlex::SGML.freeze restoring it."
			assert_equal names.split(", ").sort, %w[helper_beside lifecycle_frozen_raw]
			assert_equal frozen.split(", ").sort, %w[LifecycleFrozenRaw LifecycleFrozenRawSibling]
		end
	end

	test "compile_file only compiles the components it's given" do
		with_component_files(
			"chosen.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleChosen < Phlex::HTML
					def view_template = div { "chosen" }
				end

				class LifecycleNotChosen < Phlex::HTML
					def view_template = div { "not chosen" }
				end
			RUBY
		) do |(path)|
			Phlex::Compiler.compile_file(path, components: [LifecycleChosen])

			assert compiled_method?(LifecycleChosen, :view_template)
			refute compiled_method?(LifecycleNotChosen, :view_template)
		end
	end

	test "compile_file refuses a file that doesn't exist" do
		path = File.join(Dir.tmpdir, "phlex-missing-#{Process.pid}.rb")
		error = assert_raises(ArgumentError) { Phlex::Compiler.compile_file(path) }
		assert_equal error.message, "Can’t compile #{path} because it doesn’t exist."
	end

	test "forget only takes components" do
		error = assert_raises(ArgumentError) { Phlex::Compiler.forget(Object) }
		assert_equal error.message, "Expected a Phlex::SGML subclass, got Object."
	end

	test "compile_file can leave elements uninlined, and recompile what's already compiled" do
		with_component_files(
			"options.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleOptions < Phlex::HTML
					def view_template = div { "options" }
				end

				class LifecycleOptionsUninlined < Phlex::HTML
					def view_template = div { "uninlined" }
				end
			RUBY
		) do |(path)|
			Phlex::Compiler.compile_file(path, components: [LifecycleOptionsUninlined], inline: false)
			refute compiled_method?(LifecycleOptionsUninlined, :view_template)

			Phlex::Compiler.compile_file(path, components: [LifecycleOptions])
			first = LifecycleOptions.instance_method(:view_template).source_location
			assert compiled_method?(LifecycleOptions, :view_template)

			Phlex::Compiler.compile_file(path, components: [LifecycleOptions])
			assert_equal LifecycleOptions.instance_method(:view_template).source_location, first

			Phlex::Compiler.compile_file(path, components: [LifecycleOptions], recompile: true)
			refute_equal LifecycleOptions.instance_method(:view_template).source_location, first
			assert_equal LifecycleOptions.new.call, "<div>options</div>"
		end
	end

	test "compiling doesn't autoload a Set the component's namespace would" do
		Dir.mktmpdir do |dir|
			File.write(File.join(dir, "set.rb"), "module LifecycleAutoloadedSet; class Set; end; end\n")

			with_component_files(
				"autoloaded_set.rb" => <<~RUBY
					# frozen_string_literal: true
					module LifecycleAutoloadedSet
						autoload :Set, #{File.join(dir, 'set.rb').inspect}

						class Component < Phlex::HTML
							def view_template = div { "x" }
						end
					end
				RUBY
			) do
				Phlex::Compiler.compile(LifecycleAutoloadedSet::Component)

				assert compiled_method?(LifecycleAutoloadedSet::Component, :view_template)
				assert LifecycleAutoloadedSet.autoload?(:Set)
				assert_equal LifecycleAutoloadedSet::Component.new.call, "<div>x</div>"
			end
		end
	end

	test "a method evaluated from a string under the file's path isn't compiled from the def at its line" do
		skip "only CRuby can tell an evaluated method from a def" unless defined?(RubyVM::InstructionSequence)

		with_component_files(
			"evaluated.rb" => <<~RUBY
				# frozen_string_literal: true
				class LifecycleEvaluated < Phlex::HTML
					def view_template = div { "def" }
					class_eval "def view_template = div { 'evaluated' }", __FILE__, 3
				end
			RUBY
		) do
			Phlex::Compiler.compile(LifecycleEvaluated)

			assert_equal LifecycleEvaluated.new.call, "<div>evaluated</div>"
		end
	end
end
