# frozen_string_literal: true

module EquivalenceCases
	module CommaSeparatedTokenAttributes
		class Static < Phlex::HTML
			def view_template
				img(srcset: ["a.jpg 1x", "b.jpg 2x"], src: "a.jpg")
				link(rel: "preload", as: "image", imagesrcset: ["a.jpg 1x", "b.jpg 2x"])
				link(rel: "stylesheet", media: ["screen", "print"])
				img(sizes: ["(max-width: 40rem) min(100vw, 20rem)", "50vw"], src: "a.jpg")
				source(srcset: ["a.jpg 1x", "b.jpg 2x"], sizes: ["(max-width: 40rem) 100vw", "50vw"])
				input(type: "file", accept: ["image/png", "image/jpeg"])
			end
		end

		class Dynamic < Phlex::HTML
			def view_template
				srcs = ["a.jpg 1x", "b.jpg 2x"]
				img(srcset: srcs, src: "a.jpg")
				input(type: "file", accept: srcs)
				img(sizes: srcs, src: "a.jpg")
				source(srcset: srcs, sizes: Set.new(srcs))
				source(**{ srcset: srcs, sizes: srcs })
			end
		end

		class StringsBesideDynamicValues < Phlex::HTML
			def view_template
				src = "/a.jpg"
				img(src:, srcset: "/a.jpg 1x, /b.jpg 2x", sizes: "min(100vw, 20rem), 50vw")
				img(src:, srcset: "#{src} 1x, /b\"c.jpg 2x")
				source(srcset: "#{src} 1x, /b.jpg 2x", type: src)
				input(type: "file", accept: "image/png, .jpg", name: src)
			end
		end

		class DynamicTags < Phlex::HTML
			def view_template
				div do
					tag(:img, srcset: ["a.jpg 1x", ["b,c.jpg 2x"]])
					tag(:link, rel: "preload", as: "image", imagesrcset: ["a.jpg 1x", "b.jpg 2x"])
					tag(:link, media: ["screen", "print"], sizes: ["16x16", "32x32"])
					tag(:input, type: "file", accept: ["image/png", "image/jpeg"])
					tag(:source, srcset: ["a.jpg 1x", "b,c.jpg 2x"], sizes: ["min(100vw, 20rem)", "50vw"])
				end
			end
		end
	end
end
