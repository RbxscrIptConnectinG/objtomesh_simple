--[[
	ui - tiny retained-mode widget toolkit on top of renderer/ (ui/init.luau)

	const ui = require("@libs/luau/framework/ui")
	const app = ui.createApp({ width = 960, height = 600, title = "Demo" })
	const panel = app.root:add(ui.Frame({ position = {20, 20}, size = {300, 400}, effects = { padding = 8, listLayout = { padding = 8, itemLineAlignment = "Stretch" } } }))
	panel:add(ui.Button({ size = {0, 40}, onClick = function(btn) print("clicked") end }))
	app:run()

	Mouse: app:getMousePosition() / gui:getMousePosition() -> vector.create(x, y, 0), (0, 0) = top-left of the window (live, in widget pixel units);
	       widget:getMousePosition() -> the same relative to that widget's top-left; app:isMouseInWindow().
	Size: app:getSize() / gui:getSize() -> vector.create(w, h, 0) of the drawing area in pixels; app:getWindowSize() -> the OS window size.

	Widgets: Frame, Button, Image, ModelView, ViewportFrame, ScrollingFrame, Text, TextBox
	Common props: transparencyMethod ("blend" default | "dither" dot-pattern, for all 2D drawing of the widget: background, border, text, image), antiAlias (text glyph edges: nil / "Grayscale" smooth | "None" hard-edged 1-bit), interpolation (texture filtering of Image / ModelView / Button icon:
	                 "Linear" (default) | "Nearest Neighbor" | "Cubic" | "Cubic B-spline" | "Mitchell" | "Lanczos"), backgroundTransparency / textTransparency / imageTransparency (0 opaque .. 1 invisible; they override the optional 4th (alpha) value of the colour; `transparency` = old name of backgroundTransparency; background only - text, border, images and
	                 models stay fully visible), position, size, anchor, color {r,g,b,a}, visible, border {width=, color=}, clip, effects, LayoutOrder, name,
	  ZIndex (default 0): draw order. Higher draws on top (and wins hit tests). Any number, negatives allowed.
	  ZIndexBehavior ("Sibling" | "Global"): how a widget's descendants are ordered. Set it on app.root (everything) or on any
	    widget (that widget's subtree); unset = inherited from the parent, the root defaults to "Sibling".
	    "Sibling": ZIndex orders a widget against its siblings only; each widget and its descendants stay together
	               and children always draw above their parent. Equal ZIndex keeps insertion order (later = on top).
	    "Global":  ZIndex orders every widget of the subtree against every other one, overriding the order implied by
	               the hierarchy. Ties fall back to depth in the hierarchy (deeper = on top), then insertion order. A
	               child whose ZIndex is lower than its parent's draws behind the parent. Borders and scrollbars are
	               drawn with their widget, so with Global they can be covered by children that share its ZIndex.
	  position/size: {x, y} in pixels, or {scaleX, offsetX, scaleY, offsetY}
	  effects: { aspectRatio = {...}, listLayout = {...}, padding = ... }
	          (every widget; nil = off) things that change how a widget is sized, like Roblox's UI constraints. aspectRatio keeps the
	          width : height ratio (UIAspectRatioConstraint): "fitWithinMaxSize" (default) shrinks the widget to the largest box of
	          that ratio inside the size given by `size`; "scaleWithParentSize" keeps the dominant axis ("width" default) as given
	          by `size` and derives the other one, so with scale sizes it follows the parent. `aspectRatio = 2` is shorthand for { value = 2 }.
	  effects.listLayout (any widget, incl. ScrollingFrame; nothing is laid out unless you set it - there is no implicit list layout):
	          like Roblox's UIListLayout it stacks the widget's children, ignoring their `position`.
	          { fillDirection = "Vertical" (default) | "Horizontal",
	            padding = gap between items: pixels, or { scale, offset } (scale of the widget's size along the flow direction),
	            sortOrder = "LayoutOrder" (default: children sorted by their LayoutOrder prop, ties keep insertion order) | "Name" | function(a, b) -> boolean,
	            wraps = true (only with "Horizontal"): flows items into rows like a grid,
	            horizontalAlignment = "Left" (default) | "Center" | "Right", verticalAlignment = "Top" (default) | "Center" | "Bottom"
	              (they only matter when there is free space; along the flow direction the whole run moves, across it each item is placed on its own),
	            horizontalFlex / verticalFlex = "None" (default) | "Fill" | "SpaceBetween" | "SpaceAround" | "SpaceEvenly": how the free space is shared.
	              Along the flow direction (horizontalFlex when Horizontal, verticalFlex when Vertical):
	              Fill: the free space of a row goes to the items. Items whose size has a SCALE part along the flow direction share it in proportion
	              to that scale (two items with scale 1 get half each, scale 1 and 2 get 1/3 and 2/3; their offset part is added on top, items without
	              a scale part keep their size). When no item has a scale part, every item grows by the same amount. autoSize items count as fixed.
	              aspectRatio then acts on the grown size (e.g. dominantAxis "width" derives the height from the share the item got).
	              The Space* modes put the free space between / around the items. All of them replace the alignment along that axis.
	              Across the flow direction only "Fill" counts: every item gets the full inner width / height (= itemLineAlignment "Stretch"),
	            itemLineAlignment = "Automatic" (default: use the alignments) | "Start" | "Center" | "End" | "Stretch" (across the flow direction;
	              Stretch makes every item as wide / tall as the widget's inner area) }
	          `effects.listLayout = true` is the same as `{}`. Children with `visible = false` are skipped.
	  effects can also be an ORDERED ARRAY, index = order: effects = { { name = "listLayout", props = {...} }, { name = "outline", props = {...} }, ... }
	          (names: aspectRatio, listLayout, padding, outline, outlineContent; `enabled = false` on an entry skips it). In the dict form above
	          `outline` / `outlineContent` take one props table (or an array of them). Only the outlines can repeat; for the others the last entry wins.
	  effects.outline (UIStroke, any widget): a coloured frame OUTSIDE the widget's box, drawn behind everything else of the widget (so for a Text widget it
	          only outlines the back, not the glyphs). props: color {r,g,b,a} (default black), thickness (pixels, default 1), transparency (0..1, overrides
	          the alpha of color), positionMode ("Outer" default | "Center" | "Inner"), enabled. Outer: outside the box; Center: straddles the edge; Inner:
	          inside the box, over the background. Several outlines stack: the first one touches the box, each next one wraps around the previous
	          (red, then blue = red ring with a blue ring around it); Inner outlines stack inwards instead. Corners are square; layout and hit testing are not affected.
	  effects.outlineContent (UIStroke, any widget): outlines the CONTENT only - text, image, button icon, model / viewport - following its shape (glyph
	          edges, transparent image pixels), not the box. Same props as outline plus shader (path of the outline effect file, default "outline.glsl", searched like any effect file), lineJoin ("Round" default | "Miter" | "Bevel"). positionMode:
	          Outer grows outwards from the shape's edge, Inner is drawn inside it (over the content), Center straddles the edge. Several stack,
	          each next one wraps around the previous. Implemented with libs/luau/framework/renderer/shaders/effects/outline.glsl on an offscreen layer that is a few pixels bigger
	          than the widget (content that sticks out of the widget is cut at that edge). Costs one full-screen effect pass per outline.
	  effects.padding (UIPadding, any widget): children are laid out inside a box shrunk by this much, whether they are stacked by a list layout or placed by
	          `position`. A number = all four sides in pixels, or { left, right, top, bottom } where each is a number (pixels) or { scale, offset }
	          (left / right scale with the widget's width, top / bottom with its height). With autoSize the widget grows by the padding; a ScrollingFrame's
	          scroll range includes it. Padding does not move the widget's own text (use textPadding for that).
	  layout: { direction = "vertical"|"horizontal", gap, padding, stretch, wrap, horizontalAlignment, verticalAlignment }
	          the older form of listLayout, still accepted (`padding` = inner padding, `gap` = spacing, `stretch` = itemLineAlignment "Stretch").
	          effects.listLayout wins when both are set.
	  autoSize ("x" | "y" | "xy" | false, default false; available on EVERY widget): the widget grows to fit its content on
	          those axes - its children (positions, sizes, layout padding/gap) and its own `text`. `size` on an automatic axis
	          is the MINIMUM (a widget created with autoSize and no `size` starts at 0). Nested autoSize widgets resolve
	          inside-out. While measuring, scale components on an automatic axis count as 0 (the parent is not finished
	          yet), so scale-sized children of an autoSize axis only contribute their offset; Stretch on an automatic
	          axis stretches children to the widest/tallest one afterwards. A widget with a wrapping list layout and autoSize "x"
	          wraps at its `size` width (no wrapping when that is 0).
	Button:          hoverColor, pressedColor, disabledColor, disabled, image (texture), svg (an SVG icon instead of `image`, see Image),
	                 onClick/onPress/onRelease/onHover
	Text:            text, font, textSize (px, default 16), textColor {r,g,b[,a]}, textTransparency, align ("left"|"center"|"right"),
	                 valign ("top"|"middle"|"bottom"), wrap, lineHeight (multiplier), textPadding,
	                 autoSize (see Common props: Text defaults to "xy" when you give no `size`, or "y" with wrap),
	                 textScaled (true = the font size is chosen so the text fills the box; minTextSize/maxTextSize bound it)
	                 `size` and `position` accept {scaleX, offsetX, scaleY, offsetY} like every widget, e.g. size = {1, 0, 1, -40}
	                 is "full parent width, parent height minus 40px"; {x, y} is plain pixels.
	                 `font` is a .ttf/.otf path, a buffer holding the file's bytes, or a font.luau object, and is inherited from parent widgets, then from the
	                 app default (ui.createApp({ font = ... })). Any widget with a `text` prop draws it, so
	                 Buttons/Frames can carry labels too (Button: text centred, textPadding 6). With autoSize the widget
	                 resizes to its text and children (Text does this by default when you give no size).
	TextBox:         a Text that can be edited. text, editable (default true), multiline (Enter inserts a line break and the
	                 text wraps; otherwise Enter fires onSubmit and the box scrolls sideways), placeholder, placeholderColor,
	                 maxLength, filter(char) -> boolean, selectionColor, caretColor, focusColor, plus every Text prop.
	                 Events: onChanged(box, text), onSubmit(box, text), onFocus(box), onBlur(box).
	                 Methods: focus(), blur(), isFocused(), setText(str) (silent), selectAll().
	                 Keys: arrows (+Shift selects, +Ctrl/Alt moves by word), Home/End (+Ctrl = whole text), Backspace/Delete,
	                 Ctrl/Cmd+A/C/X/V (system clipboard), Enter, Esc (blur). Mouse: click, drag-select, Shift+click.
	Image:           texture (a Texture, or the path of a PNG / SVG file - loaded for you and cached; the same for Button `image`,
	                 and ModelView `texture`), fit = "stretch" | "contain" | "cover"; `color` is the tint; imageTransparency (0..1); optional backgroundColor {r,g,b,a} behind
	                 the picture, faded by `transparency`
	                 exProps = { [layerName] = { position = {scaleX, offsetX, scaleY, offsetY}, size = {scaleX, offsetX, scaleY, offsetY}, visible = bool, opacity = 0..1 } }
	                 (Image `texture` and Button `image`, when the source is a BOB file - a path or a buffer with its contents - with layers): the layers are drawn one by one
	                 instead of one flattened texture, and each named layer can be moved / resized / hidden / faded. position and size are relative to the image's canvas
	                 (the whole picture as `fit` places it); a layer without an entry sits where the file puts it. Layers are drawn with normal alpha blending
	                 (a layer's other blend modes are only used when the file is flattened). Ignored for other image types; see image/bob/BOB.md
	                 advanced layers: exProps[layerName].advanced = true makes that layer a real child Image widget (get it with widget:getLayerWidget(layerName)) instead of
	                 a drawn quad. Every other key of the entry goes to the widget: events (onClick / onPress / onRelease / onHover make it interactive), `effects`
	                 (outline, ...), `shaders`, `outlineContent`, `interpolation`, `color`, `imageTransparency`, `ZIndex`, `clip`, `children`, ... (position, size,
	                 visible and opacity stay relative to the image's canvas and are re-read every frame; other props are read when the widget is created).
	                 Widgets draw above plain layers, so every layer above the lowest advanced one becomes a widget too (not interactive unless it has events).
	                 Also works for Button `image`. See ui/widget/layerwidgets.luau
	                 svg = "<svg ...>markup" | "path/to/file.svg" | svg.parse() document: drawn sharp at the widget's pixel size (it is rasterized again,
	                 after svgDelay seconds, when the widget is resized; fit decides the shape, "stretch" ignores the aspect ratio). Also on Button
	                 (the icon). svgColor = what `currentColor` means in the file ({r,g,b,a} 0..1 or a CSS colour), svgScale (default 1, e.g. 2 for
	                 extra sharpness), svgDelay (default 0.12), svgMaxSize (default 2048 px per side), svgBleed (see image/svg). svg replaces
	                 `texture` (Image) / `image` (Button); set svg = nil to go back. gui:clearSvgCache() re-reads files. See image/svg for what is supported.
	ModelView:       highlight = { fillColor, fillTransparency, outlineColor, outlineTransparency, outlineThickness, outlineStyle ("Round" default | "Miter" | "Bevel"), depthMode, resolution (a cap: 0.5 or { 720, 720 }, saves GPU), lowResEdge ("Smooth" default | "Sharp": with a lower resolution, hide or show the small pixels) } (real highlight: flat fill over the visible
	                 surface + smooth outline up to 32 px, made in screen space from a depth tested mask; see README), modelTransparencyMethod ("blend" default | "dither" dot-pattern; applies to the model's imageTransparency / modelColor alpha; the ModelView `transparencyMethod` is its background), imageTransparency (0..1, fades the rendered model only; `transparency` fades the background only), model, texture, modelColor, yaw, pitch, zoom, fov, autoRotate (rad/s), zoomable,
	                 doubleSided (default true; false culls back faces - faster, but triangles must wind counter-clockwise)
	                 Material maps (textures or file paths, red channel): normalMap (tangent space), roughnessMap, metalnessMap, ambientOcclusionMap; values: roughness (multiplies the
	                 map, or the roughness itself; default 1 with a map, 0.5 without), metalness (default 1 with a map, 0 without), ambientOcclusionStrength (0..1, default 1),
	                 normalMapFormat = "OpenGL" (default, green up) | "DirectX" (green down). Any map or value switches the model to per-pixel lighting (one directional light,
	                 GGX specular, no environment map); without them it is lit as before. Same fields on scene objects.
	ViewportFrame:   scene = a world from scene.luau: scene.new() (world:addModel(model, size, cframe)) or a plain table { camera, light, objects } - see scene.luau.
	                 Several models share one view and occlude each other; each object has its own color, texture, shaders, ... `color` is the background; viewShaders: effect shaders
	                 over the whole scene render (background excluded); `shaders` works as on every widget.
	shaders (any widget): { ["datamosh.glsl"] = { blockSize = 24 }, ["chromatic.glsl"] = { order = 1 } } - GLSL effect files run over the widget's own drawing
	                 (background, image, text, model; not its children, border or scrollbar). viewShaders (ModelView): the same, for the model render only.
	                 `resolution = 0.5` or `{ 1280, 720 }` in an effect's table makes that pass run smaller than the window (a cap, to save GPU; same key in `highlight` and in
	                 the environment's ambientOcclusion). Ships: datamosh, chromatic, pixelate. See README "Effect shaders" and fx.luau for the file format.
	ScrollingFrame:  scrollY, scrollSpeed, scrollbarColor, thumbColor  (always clips; wheel + scrollbar drag)

]]

-- The implementation lives in the files next to this one; each returns what it defines and the public API is assembled below.
--   widget/          Widget class + the constructors (Frame, Button, ...) in init.luau; its methods come from textwidget / textbox / layout / draw / layerwidgets next to it
--   gui.luau         GUI class: input, focus, picking, update and draw     (ui.new)
--   app.luau         window + renderer + gui + main loop                   (ui.createApp)
--   props.luau       small helpers for reading props (udim, alpha, interpolation names) and BAR_W
--   effects.luau     sizing rules: the `effects` prop, aspect ratio, child sizes
--   matrix.luau      hit testing and the ModelView camera / material
--   text/ (font.luau, layout.luau), window/ (glfw.luau, theme.luau), scene/, imgui/   libraries used by the files above
const widget = require("@self/widget")
const gui = require("@self/gui")
const app = require("@self/app")

export type AppOptions = app.AppOptions

const ui: any = {
	Frame = widget.Frame,
	Button = widget.Button,
	Image = widget.Image,
	ModelView = widget.ModelView,
	ViewportFrame = widget.ViewportFrame,
	ScrollingFrame = widget.ScrollingFrame,
	Text = widget.Text,
	TextBox = widget.TextBox,
	new = gui.new,
}

-- The app hands this table out as `app.renderer.UIFW` (React looks element constructors up there), so it is passed in.
function ui.createApp(opts: AppOptions?): any
	return app.createApp(ui, opts)
end

return ui
