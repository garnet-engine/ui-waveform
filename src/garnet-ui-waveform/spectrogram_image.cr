module Garnet::UI::Waveform
  # Turns the visible part of a buffer into an RGBA spectrogram image: one
  # column per STFT frame (about one per pixel), rows on a logarithmic
  # frequency axis from `min_hz` (bottom) to Nyquist (top), colored by
  # level between `floor_db` and 0 dBFS.
  struct SpectrogramImage
    getter width : Int32
    getter height : Int32
    # Top-down RGBA8 pixels.
    getter pixels : Bytes
    getter spectrogram : AE::Spectrogram

    def initialize(@width : Int32, @height : Int32, @pixels : Bytes, @spectrogram : AE::Spectrogram)
    end

    # Builds the image for *viewport* over *buffer* with *rows* frequency rows.
    def self.build(buffer : AE::SampleBuffer, viewport : Viewport, rows : Int32 = 256, fft_size : Int32 = 1024,
                   channel : Int32? = nil, floor_db : Float64 = -100.0, min_hz : Float64 = 20.0) : SpectrogramImage?
      first, last = viewport.visible_range
      return if last <= first || rows <= 0
      hop = {viewport.frames_per_pixel.ceil.to_i, 1}.max
      spectrogram = AE::Spectrogram.compute(buffer, first, last - first, fft_size: fft_size, hop: hop,
        channel: channel, floor_db: floor_db)
      return if spectrogram.columns == 0
      ranges = row_bins(spectrogram, rows, min_hz)
      pixels = Bytes.new(spectrogram.columns * rows * 4)
      spectrogram.columns.times do |column|
        values = spectrogram.column(column)
        ranges.each_with_index do |(low, high), row|
          level = values[low]
          (low + 1..high).each { |bin| level = values[bin] if values[bin] > level }
          color = color_of(((level - floor_db) / -floor_db).clamp(0.0, 1.0))
          offset = ((rows - 1 - row) * spectrogram.columns + column) * 4
          pixels[offset] = color[0]
          pixels[offset + 1] = color[1]
          pixels[offset + 2] = color[2]
          pixels[offset + 3] = 255_u8
        end
      end
      new(spectrogram.columns, rows, pixels, spectrogram)
    end

    # The FFT bins `{low, high}` (inclusive) each row covers, bottom row first.
    def self.row_bins(spectrogram : AE::Spectrogram, rows : Int32, min_hz : Float64) : Array({Int32, Int32})
      nyquist = spectrogram.sample_rate / 2.0
      bin_hz = nyquist / (spectrogram.bins - 1)
      low_hz = min_hz.clamp(bin_hz, nyquist)
      ratio = nyquist / low_hz
      Array({Int32, Int32}).new(rows) do |row|
        from = low_hz * ratio ** (row / rows)
        to = low_hz * ratio ** ((row + 1) / rows)
        low = (from / bin_hz).round.to_i.clamp(0, spectrogram.bins - 1)
        high = (to / bin_hz).round.to_i.clamp(low, spectrogram.bins - 1)
        {low, high}
      end
    end

    # A dark-to-bright ramp (black, purple, red, orange, yellow, white) for
    # a level from 0 to 1.
    def self.color_of(level : Float64) : {UInt8, UInt8, UInt8}
      stops = { {0.0, 0.0, 0.0}, {0.25, 0.05, 0.4}, {0.7, 0.1, 0.35}, {0.95, 0.45, 0.1}, {1.0, 0.85, 0.3}, {1.0, 1.0, 0.95} }
      scaled = level.clamp(0.0, 1.0) * (stops.size - 1)
      index = {scaled.floor.to_i, stops.size - 2}.min
      t = scaled - index
      a, b = stops[index], stops[index + 1]
      {channel(a[0], b[0], t), channel(a[1], b[1], t), channel(a[2], b[2], t)}
    end

    private def self.channel(from : Float64, to : Float64, t : Float64) : UInt8
      ((from + (to - from) * t) * 255).round.clamp(0.0, 255.0).to_u8
    end

    # The image as a texture to draw.
    def texture : Graphics::Texture
      Graphics::Texture.new(Graphics::Image.new(width, height, pixels))
    end
  end
end
