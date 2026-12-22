# frozen_string_literal: true

module EquivalenceCases
	module KeysBeforeSplat
		class Collected
			def initialize(result, log)
				@result = result
				@log = log
			end

			def to_hash
				@log << :to_hash
				raise "to_hash" if @result == :raise
				@result
			end
		end

		class Described
			def initialize(log)
				@log = log
			end

			def to_s
				@log << :to_s
				"described"
			end
		end

		SPLATS = {
			"nothing" => -> (_) {},
			"an empty Hash" => -> (_) { {} },
			"other keys" => -> (_) { { id: "a", data: { x: 1 }, href: "javascript:x", hidden: true } },
			"a repeated key" => -> (_) { { title: "b", class: "again", id: "a" } },
			"a repeated key without a value" => -> (_) { { class: nil } },
			"a repeated name" => -> (_) { { "class" => "string" } },
			"String keys" => -> (_) { { "id" => "a", "data-x" => "b" } },
			"a key that isn't a name" => -> (_) { { 1 => "a" } },
			"an unsafe name" => -> (_) { { onclick: "x" } },
			"a value Ruby writes" => -> (log) { { id: Described.new(log) } },
			"a Hash with a default" => -> (_) { Hash.new("default").merge!(id: "a") },
			"equal keys compared by identity" => -> (_) { {}.compare_by_identity.tap { |hash| 2.times { |i| hash["title".dup] = i } } },
			"a subclass of Hash" => -> (_) { Class.new(Hash)[id: "a"] },
			"to_hash" => -> (log) { Collected.new({ id: "a" }, log) },
			"to_hash returning something else" => -> (log) { Collected.new(1, log) },
			"to_hash raising" => -> (log) { Collected.new(:raise, log) },
			"an Integer" => -> (_) { 1 },
			"an Array" => -> (_) { [[:id, "a"]] },
			"false" => -> (_) { false },
		}.freeze

		class KeysBeforeSplat < Phlex::HTML
			def self.equivalence_scenarios
				values = { "plain" => -> (_) { "a&\"b" }, "nil" => -> (_) {}, "written by Ruby" => -> (log) { [Described.new(log)] } }

				SPLATS.to_a.product(values.to_a, [nil, ["wanted"]]).to_h do |(splat_name, splat), (value_name, value), fragments|
					scenario = -> (klass) do
						log = []
						buffer = +""
						error = begin
							klass.new(value.call(log), splat.call(log), log).call(buffer, **(fragments ? { fragments: } : {})) { "block" }
							nil
						rescue => e
							[e.class, e.message.gsub(/0x\h+/, "")]
						end

						[buffer, log, error]
					end

					["#{splat_name} after #{value_name}#{' with fragments' if fragments}", scenario]
				end
			end

			def initialize(value, splat, log)
				@value = value
				@splat = splat
				@log = log
			end

			def view_template(&)
				p(**logged(:only, {}))
				div(class: @value, **@splat) { "content" }
				div(class: logged(:value, @value), style: { color: "red" }, **logged(:splat, @splat))
				a(class: "literal", href: @value, data: { x: @value }, **@splat) { @value }
				object(data: @value, **@splat) { plain "nested" }
				input(type: "text", value: @value, **@splat)
				section(class: @value, **@splat, &)
				fragment("wanted") { span(class: @value, **@splat) { "wanted" } }
				p(onclick: @value, **@splat)
			end

			def logged(name, value)
				@log << name
				value
			end
		end
	end
end
