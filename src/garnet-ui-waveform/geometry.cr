module Garnet::UI::Waveform
  # What the waveform view draws, as plain numbers: per-channel lanes, the
  # min/max/RMS column per pixel when zoomed out, and the individual
  # samples (as points to join and dot) when zoomed in past
  # `SAMPLE_VIEW_BELOW` frames per pixel. Painting turns these into paths,
  # and specs check them directly.
  module Geometry
    # At fewer frames per pixel than this, samples are drawn as a line
    # through points instead of min/max columns.
    SAMPLE_VIEW_BELOW = 1.0
    # At fewer frames per pixel than this, each sample also gets a dot.
    SAMPLE_DOTS_BELOW = 1.0 / 6

    # A sample's position in a lane: x in pixels and the sample value.
    record SamplePoint, x : Float64, frame : Int32, value : Float32

    # The vertical extent `{top, height}` of *channel*'s lane when
    # *channels* lanes share *height* pixels.
    def self.lane(channel : Int32, channels : Int32, height : Float64) : {Float64, Float64}
      lane_height = height / {channels, 1}.max
      {channel * lane_height, lane_height}
    end

    # The y of *value* (-1..1) in a lane at *top* of *height*; full scale
    # leaves a small margin.
    def self.y_of(value : Float32 | Float64, top : Float64, height : Float64) : Float64
      middle = top + height / 2
      middle - value.to_f64.clamp(-1.0, 1.0) * (height / 2 - 1.0)
    end

    def self.sample_view?(viewport : Viewport) : Bool
      viewport.frames_per_pixel < SAMPLE_VIEW_BELOW
    end

    def self.sample_dots?(viewport : Viewport) : Bool
      viewport.frames_per_pixel < SAMPLE_DOTS_BELOW
    end

    # One exact min/max/RMS column per pixel across the view.
    def self.columns(model : WaveformModel, channel : Int32) : Array(AE::PeakColumn)
      viewport = model.viewport
      count = viewport.width.ceil.to_i
      model.pyramid.columns(channel, viewport.start, viewport.frames_per_pixel, count)
    end

    # The samples on *channel* in view, plus one either side so the line
    # reaches the edges.
    def self.samples(model : WaveformModel, channel : Int32) : Array(SamplePoint)
      viewport = model.viewport
      first, last = viewport.visible_range
      first = {first - 1, 0}.max
      last = {last + 1, model.buffer.frames}.min
      return [] of SamplePoint if last <= first
      values = model.buffer.read_channel(channel, first, last - first)
      Array(SamplePoint).new(values.size) do |index|
        frame = first + index
        SamplePoint.new(viewport.x_of(frame.to_f64), frame, values[index])
      end
    end
  end
end
