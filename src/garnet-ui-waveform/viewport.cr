module Garnet::UI::Waveform
  # The visible time window: which frame sits at the left edge and how many
  # frames one pixel covers. Pure arithmetic, no UI.
  #
  # Zooming in past one frame per pixel is allowed down to
  # `MIN_FRAMES_PER_PIXEL` so individual samples can be seen and moved;
  # zooming out stops when the whole buffer fits the width.
  class Viewport
    MIN_FRAMES_PER_PIXEL = 1.0 / 64

    getter start : Float64 = 0.0
    getter frames_per_pixel : Float64 = 64.0
    getter width : Float64 = 1.0
    getter total_frames : Int32 = 0
    # Advances whenever the window changes.
    getter revision : UInt64 = 0_u64

    def initialize(@width : Float64 = 800.0, @frames_per_pixel : Float64 = 64.0)
      raise ArgumentError.new("Viewport width must be > 0") unless @width > 0 && @width.finite?
      clamp
    end

    # The frame (fractional) under pixel *x*.
    def frame_at(x : Float64) : Float64
      @start + x * @frames_per_pixel
    end

    # The pixel of frame *frame*.
    def x_of(frame : Float64) : Float64
      (frame - @start) / @frames_per_pixel
    end

    # Visible frames as `{first, last}` (`last` exclusive), clamped to the buffer.
    def visible_range : {Int32, Int32}
      first = @start.floor.clamp(0.0, @total_frames.to_f64).to_i
      last = (@start + @width * @frames_per_pixel).ceil.clamp(first.to_f64, @total_frames.to_f64).to_i
      {first, last}
    end

    def max_frames_per_pixel : Float64
      {@total_frames / @width, MIN_FRAMES_PER_PIXEL}.max
    end

    def width=(width : Float64) : Nil
      return if width == @width || !(width > 0) || !width.finite?
      @width = width
      changed
    end

    def total_frames=(frames : Int32) : Nil
      return if frames == @total_frames
      @total_frames = frames
      changed
    end

    def start=(value : Float64) : Nil
      @start = value
      changed
    end

    def frames_per_pixel=(value : Float64) : Nil
      @frames_per_pixel = value
      changed
    end

    # Multiplies the zoom by *factor* (> 1 zooms in) keeping the frame under
    # *anchor_x* in place.
    def zoom(factor : Float64, anchor_x : Float64 = @width / 2) : Nil
      raise ArgumentError.new("Zoom factor must be > 0") unless factor > 0 && factor.finite?
      anchor = frame_at(anchor_x)
      @frames_per_pixel /= factor
      @frames_per_pixel = @frames_per_pixel.clamp(MIN_FRAMES_PER_PIXEL, max_frames_per_pixel)
      @start = anchor - anchor_x * @frames_per_pixel
      changed
    end

    # Scrolls by *pixels* (positive moves later in time).
    def scroll(pixels : Float64) : Nil
      @start += pixels * @frames_per_pixel
      changed
    end

    # Shows the whole buffer.
    def fit : Nil
      @frames_per_pixel = max_frames_per_pixel
      @start = 0.0
      changed
    end

    # Zooms to show frames `[first, last)`.
    def show_range(first : Int32, last : Int32) : Nil
      return if last <= first
      @frames_per_pixel = ((last - first) / @width).clamp(MIN_FRAMES_PER_PIXEL, max_frames_per_pixel)
      @start = first.to_f64
      changed
    end

    # Scrolls the least amount that brings *frame* into view, keeping a
    # *margin* of pixels.
    def reveal(frame : Int32, margin : Float64 = 0.0) : Nil
      x = x_of(frame.to_f64)
      if x < margin
        @start = frame - margin * @frames_per_pixel
      elsif x > @width - margin
        @start = frame - (@width - margin) * @frames_per_pixel
      else
        return
      end
      changed
    end

    private def changed : Nil
      clamp
      @revision += 1
    end

    private def clamp : Nil
      # With nothing to show yet, keep the requested zoom.
      @frames_per_pixel = @frames_per_pixel.clamp(MIN_FRAMES_PER_PIXEL, max_frames_per_pixel) if @total_frames > 0
      limit = {@total_frames - @width * @frames_per_pixel, 0.0}.max
      @start = @start.clamp(0.0, limit)
    end
  end
end
