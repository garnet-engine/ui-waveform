module Garnet::UI::Waveform
  # How the view shows the audio.
  enum DisplayMode
    Waveform
    Spectrogram
    # Waveform on top, spectrogram below.
    Split
  end

  # Colors the waveform view paints with.
  struct Palette
    getter background : Garnet::Color
    getter lane : Garnet::Color
    getter center_line : Garnet::Color
    getter peak : Garnet::Color
    getter rms : Garnet::Color
    getter selection : Garnet::Color
    getter region : Garnet::Color
    getter loop : Garnet::Color
    getter marker : Garnet::Color
    getter playhead : Garnet::Color
    getter preview : Garnet::Color

    def initialize(@background = Palette.rgb(0x16181b), @lane = Palette.rgb(0x1d2024), @center_line = Palette.rgb(0x2f343a),
                   @peak = Palette.rgb(0x5fb3d9), @rms = Palette.rgb(0x9ad4ee),
                   @selection = Garnet::Color.new(0.4_f32, 0.65_f32, 0.95_f32, 0.25_f32),
                   @region = Garnet::Color.new(0.55_f32, 0.45_f32, 0.85_f32, 0.18_f32),
                   @loop = Palette.rgb(0x46a758), @marker = Palette.rgb(0xe0b04a), @playhead = Palette.rgb(0xe5484d),
                   @preview = Palette.rgb(0xf2a33a))
    end

    def self.dark : self
      new
    end

    # A color from a `0xRRGGBB` integer.
    def self.rgb(value : Int) : Garnet::Color
      Garnet::Color.new(((value >> 16) & 0xff) / 255_f32, ((value >> 8) & 0xff) / 255_f32, (value & 0xff) / 255_f32, 1_f32)
    end
  end

  # A waveform and spectrogram editor widget over a `WaveformModel`.
  #
  # Drag to select (snapped to zero crossings), click to seek, drag a
  # selection edge, marker or loop point to move it, and use the wheel to
  # scroll (⌘/Ctrl-wheel zooms); Shift-press extends the selection. Zoomed in far enough,
  # the view switches from min/max/RMS columns to the samples themselves,
  # with a dot per sample at the closest zoom.
  #
  # The view never edits a document. Gestures and keys become model
  # commands, which queue operations for the host
  # (`WaveformModel#take_operations`); the host applies them and calls
  # `WaveformModel#sync` each frame. The view rebuilds its overlay nodes
  # from a `UI::BeforeLayout` hook when the model changed.
  #
  # Keyboard (when focused, as a `UI::KeyInputHandler`; other keys reach the
  # application): ←/→ move the playhead by ten pixels (Shift: a screen),
  # Home/End jump to the ends, Delete/Backspace delete the selection,
  # ⌘/Ctrl-A selects all, Escape clears the selection, Page Up/Down zoom,
  # ⌘/Ctrl-Z, -Shift-Z and -Y are passed to the host, ⌘/Ctrl-C and -X queue
  # clipboard edits, M adds a marker and L loops the selection.
  #
  # Test ids: `waveform`, `waveform-selection`, `waveform-playhead`,
  # `waveform-loop-start`, `waveform-loop-end`, `waveform-marker:<id>` and
  # `waveform-region:<id>`. Each overlay's accessibility bounds are where
  # it is drawn.
  class WaveformView
    include KeyInputHandler
    alias L = Garnet::Layout

    # Width in pixels of the grab handles exposed for markers and loop points.
    HANDLE_WIDTH = WaveformModel::HANDLE_PIXELS * 2

    getter entity : Entity
    getter model : WaveformModel
    getter palette : Palette
    property mode : DisplayMode
    # Frequency rows in the spectrogram image.
    getter spectrogram_rows : Int32

    @synced : Tuple(UInt64, Float64, DisplayMode)? = nil
    @height = 200.0
    @pointer_x = 0.0
    @spectrogram : Graphics::Texture? = nil
    @spectrogram_key : Tuple(UInt64, Int32, Float64, Float64)? = nil
    @spectrogram_buffer : AE::SampleBuffer? = nil

    def initialize(@model : WaveformModel, *, @palette : Palette = Palette.dark, @mode : DisplayMode = DisplayMode::Waveform,
                   @spectrogram_rows : Int32 = 256)
      @entity = Widgets.panel(Style.new(layout: L::Style.new(grow: 1, min_width: 0, min_height: 0),
        background: @palette.background, clip: true))
      @entity << Interactive.new
      @entity << KeyInputHost.new(self)
      @entity << BeforeLayout.new { sync; nil }
      @entity << CursorHint.new(:text)
      @entity << Semantics.new(:slider, "Waveform", test_id: "waveform")
      @entity << WheelHandler.event { |wheel| wheel(wheel) }
      @entity << ContentPaint.new { |canvas, width, height| paint(canvas, width, height) }
      wire
      sync
    end

    # Rebuilds the overlay nodes (selection, playhead, loop points, markers
    # and regions) if the model, size or mode changed since the last call.
    # The view calls it before each layout and after its own input. Returns
    # whether anything was rebuilt.
    def sync : Bool
      key = {model.revision, @height, mode}
      return false if key == @synced
      @synced = key
      rebuild_overlays
      true
    end

    def copy_selection(&write : String ->) : Bool
      range = model.selection || return false
      return false unless model.copy_selection
      write.call(range_text(range))
      true
    end

    def cut_selection(&write : String ->) : Bool
      range = model.selection || return false
      return false unless model.cut_selection
      write.call(range_text(range))
      sync
      true
    end

    def value_text : String?
      if range = model.selection
        "Selected #{range.start} to #{range.end}"
      else
        "#{model.buffer.frames} frames"
      end
    end

    def handle_escape : Bool
      return false unless model.selection
      model.selection = nil
      sync
      true
    end

    def handle_key(stroke : KeyStroke) : Bool
      return false if stroke.release?
      handled = stroke.primary? ? command_key(stroke) : plain_key(stroke)
      sync if handled
      handled
    end

    # ⌘/Ctrl shortcuts (copy and cut come through `#copy_selection` and
    # `#cut_selection`).
    private def command_key(stroke : KeyStroke) : Bool
      case stroke.key
      when .a? then model.select_all
      when .z? then model.request(stroke.shift? ? WaveformModel::Request::Redo : WaveformModel::Request::Undo)
      when .y? then model.request(WaveformModel::Request::Redo)
      else          return false
      end
      true
    end

    private def plain_key(stroke : KeyStroke) : Bool
      viewport = model.viewport
      case stroke.key
      when .left?, .right?       then step(stroke.key.left?, stroke.shift?)
      when .home?                then seek(0)
      when .end?                 then seek(model.buffer.frames)
      when .backspace?, .delete? then return model.delete_selection
      when .page_up?             then viewport.zoom(2.0, @pointer_x)
      when .page_down?           then viewport.zoom(0.5, @pointer_x)
      when .escape?              then return handle_escape
      when .m?                   then model.add_marker(model.selection.try(&.start) || model.playhead || 0)
      when .l?                   then return model.loop_selection
      else                            return false
      end
      true
    end

    # ←/→: ten pixels, or a screen when *wide*.
    private def step(left : Bool, wide : Bool) : Nil
      viewport = model.viewport
      pixels = wide ? viewport.width : 10.0
      step = {(pixels * viewport.frames_per_pixel).round.to_i, 1}.max
      seek((model.seek_request || model.playhead || 0) + (left ? -step : step))
    end

    # The view-local rectangle `{x, y, width, height}` of the overlay with
    # *test_id*, as last synced, or nil when it isn't shown.
    def overlay_bounds(test_id : String) : Tuple(Float64, Float64, Float64, Float64)?
      overlays.each do |(id, _label, x, width)|
        return {x, 0.0, width, @height} if id == test_id
      end
      nil
    end

    private def range_text(range : AE::FrameRange) : String
      {"start" => range.start, "end" => range.end, "sample_rate" => model.buffer.sample_rate}.to_json
    end

    private def seek(frame : Int32) : Nil
      frame = frame.clamp(0, model.buffer.frames)
      model.request_seek(frame)
      model.viewport.reveal(frame, model.viewport.width * 0.1)
    end

    # Every overlay as `{test_id, label, x, width}` in view pixels; those
    # wholly outside the view are left out.
    private def overlays : Array(Tuple(String, String, Float64, Float64))
      list = [] of Tuple(String, String, Float64, Float64)
      width = model.viewport.width
      add = ->(id : String, label : String, x : Float64, w : Float64) do
        list << {id, label, x, w} if x + w >= 0 && x <= width
        nil
      end
      model.regions.each do |region|
        x = model.x_of(region.start)
        add.call("waveform-region:#{region.id}", region.name || region.id, x, model.x_of(region.end) - x)
      end
      if selection = model.selection
        x = model.x_of(selection.start)
        add.call("waveform-selection", "Selection", x, {model.x_of(selection.end) - x, 1.0}.max)
      end
      if loop = model.loop
        add.call("waveform-loop-start", "Loop start", model.x_of(loop.start) - HANDLE_WIDTH / 2, HANDLE_WIDTH)
        add.call("waveform-loop-end", "Loop end", model.x_of(loop.end) - HANDLE_WIDTH / 2, HANDLE_WIDTH)
      end
      model.markers.each do |marker|
        add.call("waveform-marker:#{marker.id}", marker.name || marker.id, model.x_of(marker.frame) - HANDLE_WIDTH / 2, HANDLE_WIDTH)
      end
      if playhead = model.playhead
        add.call("waveform-playhead", "Playhead", model.x_of(playhead) - 1, 2.0)
      end
      list
    end

    private def rebuild_overlays : Nil
      @entity.children.to_a.each do |child|
        child.kill!
        @entity.delete(child)
      end
      overlays.each do |(id, label, x, width)|
        node = Widgets.panel(Style.new(layout: L::Style.new(absolute: true, x: x, y: 0,
          width: L::Length.points(width), height: L::Length.points(@height))))
        node << Semantics.new(id == "waveform-selection" ? Role::Status : Role::Slider, label, test_id: id)
        @entity << node
      end
    end

    private def wheel(wheel : Wheel) : Tuple(Float32, Float32)
      dx, dy = wheel.delta_x, wheel.delta_y
      if wheel.primary?
        model.viewport.zoom(::Math.exp(-dy * 0.01), @pointer_x)
      else
        model.viewport.scroll((dx.abs > 0 ? dx : dy).to_f64)
      end
      sync
      {dx, dy}
    end

    private def wire : Nil
      state = @entity[Interactive].state
      state.on(:pointer_down) do |event|
        point = event.local_position || next
        @pointer_x = point[0].to_f64
        model.press(@pointer_x, event.shift?)
      end
      state.on(:pointer_move) do |event|
        point = event.local_position || next
        @pointer_x = point[0].to_f64
        model.drag(@pointer_x) unless model.drag_target.none?
      end
      state.on(:pointer_up) do |event|
        point = event.local_position
        @pointer_x = point[0].to_f64 if point
        event.defer do
          model.release(@pointer_x) unless model.drag_target.none?
          sync
          nil
        end
      end
      state.on(:pointer_cancel) { |_event| model.cancel_drag }
      state.on(:blur) { |_event| model.cancel_drag }
    end

    private def paint(canvas : Graphics::Recorder, width : Float32, height : Float32) : Nil
      model.viewport.width = width.to_f64 if width > 0
      @height = height.to_f64
      canvas.fill(rect(0, 0, width, height), palette.background)
      wave_height, spectrum_top = case mode
                                  in .waveform?    then {height.to_f64, nil}
                                  in .spectrogram? then {0.0, 0.0}
                                  in .split?       then {height / 2.0, height / 2.0}
                                  end
      paint_spans(canvas, height.to_f64)
      paint_waveform(canvas, wave_height) if wave_height > 0
      paint_spectrogram(canvas, spectrum_top, height - spectrum_top) if spectrum_top
      paint_lines(canvas, height.to_f64)
    end

    private def paint_spans(canvas : Graphics::Recorder, height : Float64) : Nil
      model.regions.each do |region|
        x = model.x_of(region.start)
        canvas.fill(rect(x, 0, model.x_of(region.end) - x, height), palette.region)
      end
      if loop = model.loop
        x = model.x_of(loop.start)
        canvas.fill(rect(x, 0, model.x_of(loop.end) - x, height), palette.loop.with_alpha(0.08_f32))
      end
      if selection = model.selection
        x = model.x_of(selection.start)
        canvas.fill(rect(x, 0, {model.x_of(selection.end) - x, 1.0}.max, height), palette.selection)
      end
    end

    private def paint_waveform(canvas : Graphics::Recorder, height : Float64) : Nil
      channels = model.buffer.channels
      sample_view = Geometry.sample_view?(model.viewport)
      channels.times do |channel|
        top, lane = Geometry.lane(channel, channels, height)
        middle = top + lane / 2
        canvas.stroke(line(0, middle, model.viewport.width, middle), palette.center_line, Vector::Stroke.new(width: 1.0))
        next if model.buffer.empty?
        if sample_view
          paint_samples(canvas, channel, top, lane)
        else
          paint_columns(canvas, channel, top, lane)
        end
      end
    end

    private def paint_columns(canvas : Graphics::Recorder, channel : Int32, top : Float64, lane : Float64) : Nil
      columns = Geometry.columns(model, channel)
      peaks = Vector::Path.build do |path|
        columns.each_with_index do |column, x|
          high = Geometry.y_of(column.max, top, lane)
          low = Geometry.y_of(column.min, top, lane)
          path.rect(x.to_f32, high.to_f32, 1_f32, {low - high, 1.0}.max.to_f32)
        end
      end
      canvas.fill(peaks, palette.peak)
      rms = Vector::Path.build do |path|
        columns.each_with_index do |column, x|
          level = {column.rms, column.max.abs, column.min.abs}.min
          next if level <= 0
          high = Geometry.y_of(level, top, lane)
          low = Geometry.y_of(-level, top, lane)
          path.rect(x.to_f32, high.to_f32, 1_f32, (low - high).to_f32)
        end
      end
      canvas.fill(rms, palette.rms)
    end

    private def paint_samples(canvas : Graphics::Recorder, channel : Int32, top : Float64, lane : Float64) : Nil
      points = Geometry.samples(model, channel)
      return if points.empty?
      trace = Vector::Path.build do |path|
        points.each_with_index do |point, index|
          x, y = point.x.to_f32, Geometry.y_of(point.value, top, lane).to_f32
          index == 0 ? path.move_to(x, y) : path.line_to(x, y)
        end
      end
      canvas.stroke(trace, palette.peak, Vector::Stroke.new(width: 1.5))
      return unless Geometry.sample_dots?(model.viewport)
      dots = Vector::Path.build do |path|
        points.each do |point|
          y = Geometry.y_of(point.value, top, lane)
          path.rect((point.x - 2).to_f32, (y - 2).to_f32, 4_f32, 4_f32)
        end
      end
      canvas.fill(dots, palette.rms)
    end

    private def paint_spectrogram(canvas : Graphics::Recorder, top : Float64, height : Float64) : Nil
      return if height <= 0 || model.buffer.empty?
      viewport = model.viewport
      key = {viewport.revision, spectrogram_rows, viewport.start, viewport.frames_per_pixel}
      unless key == @spectrogram_key && model.buffer.same?(@spectrogram_buffer)
        @spectrogram_key = key
        @spectrogram_buffer = model.buffer
        @spectrogram = SpectrogramImage.build(model.buffer, viewport, spectrogram_rows).try(&.texture)
      end
      texture = @spectrogram || return
      first, last = viewport.visible_range
      x = viewport.x_of(first.to_f64)
      width = (last - first) / viewport.frames_per_pixel
      canvas.save do
        canvas.translate(x.to_f32, top.to_f32)
        canvas.draw_image(Graphics::TextureRegion.new(texture), width, height)
      end
    end

    private def paint_lines(canvas : Graphics::Recorder, height : Float64) : Nil
      if loop = model.loop
        {loop.start, loop.end}.each do |frame|
          x = model.x_of(frame)
          canvas.stroke(line(x, 0, x, height), palette.loop, Vector::Stroke.new(width: 2.0))
        end
      end
      model.markers.each do |marker|
        x = model.x_of(marker.frame)
        canvas.stroke(line(x, 0, x, height), palette.marker, Vector::Stroke.new(width: 1.5))
        canvas.fill(rect(x - 4, 0, 8, 8), palette.marker)
      end
      if (frame = model.drag_frame) && model.dragging_handle?
        x = model.x_of(model.snap(frame))
        canvas.stroke(line(x, 0, x, height), palette.preview, Vector::Stroke.new(width: 1.5))
      end
      if playhead = model.playhead
        x = model.x_of(playhead)
        canvas.stroke(line(x, 0, x, height), palette.playhead, Vector::Stroke.new(width: 1.5))
      end
    end

    private def rect(x : Number, y : Number, width : Number, height : Number) : Vector::Path
      Vector::Path.build { |path| path.rect(x.to_f32, y.to_f32, {width.to_f32, 0_f32}.max, {height.to_f32, 0_f32}.max) }
    end

    private def line(x0 : Number, y0 : Number, x1 : Number, y1 : Number) : Vector::Path
      Vector::Path.build do |path|
        path.move_to(x0.to_f32, y0.to_f32)
        path.line_to(x1.to_f32, y1.to_f32)
      end
    end
  end
end
