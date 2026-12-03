require "./spec_helper"

describe WF::Geometry do
  it "splits lanes per channel and maps values into them" do
    WF::Geometry.lane(1, 2, 200.0).should eq({100.0, 100.0})
    WF::Geometry.y_of(0.0, 100.0, 100.0).should eq(150.0)
    WF::Geometry.y_of(1.0, 100.0, 100.0).should eq(101.0)
    WF::Geometry.y_of(-2.0, 100.0, 100.0).should eq(199.0)
  end

  it "draws exact min/max columns zoomed out and samples zoomed in" do
    model = WF::WaveformModel.new(SpecSignals.sine(100.0, 48_000), 100.0)
    WF::Geometry.sample_view?(model.viewport).should be_false
    columns = WF::Geometry.columns(model, 0)
    columns.size.should eq(100)
    # Each 480-frame column holds a full 100 Hz cycle.
    columns.each do |column|
      column.max.should be_close(0.5, 1e-3)
      column.min.should be_close(-0.5, 1e-3)
      column.rms.should be_close(0.5 / ::Math.sqrt(2), 1e-3)
    end
    model.viewport.show_range(1000, 1050)
    WF::Geometry.sample_view?(model.viewport).should be_true
    WF::Geometry.sample_dots?(model.viewport).should be_false
    points = WF::Geometry.samples(model, 0)
    points.first.frame.should eq(999)
    points.last.frame.should eq(1050)
    points[1].x.should eq(0.0)
    points[1].value.should eq(model.buffer.read_channel(0, 1000, 1)[0])
    model.viewport.show_range(1000, 1010)
    WF::Geometry.sample_dots?(model.viewport).should be_true
  end
end

describe WF::SpectrogramImage do
  it "renders a tone as a bright row on a log frequency axis" do
    buffer = SpecSignals.sine(1000.0, 48_000)
    viewport = WF::Viewport.new(100.0)
    viewport.total_frames = buffer.frames
    viewport.fit
    image = WF::SpectrogramImage.build(buffer, viewport, rows: 64).should_not be_nil
    image.width.should eq(100)
    image.height.should eq(64)
    image.pixels.size.should eq(100 * 64 * 4)
    # Find the brightest row in a middle column; it must hold 1 kHz.
    column = 50
    brightness = (0...64).map do |row|
      offset = (row * image.width + column) * 4
      image.pixels[offset].to_i + image.pixels[offset + 1] + image.pixels[offset + 2]
    end
    row = brightness.index(brightness.max).should_not be_nil
    ranges = WF::SpectrogramImage.row_bins(image.spectrogram, 64, 20.0)
    low, high = ranges[63 - row]
    image.spectrogram.bin_frequency(low).should be <= 1000.0 + image.spectrogram.bin_frequency(1)
    image.spectrogram.bin_frequency(high).should be >= 1000.0 - image.spectrogram.bin_frequency(1)
  end

  it "maps levels to a ramp from black to near white" do
    WF::SpectrogramImage.color_of(0.0).should eq({0_u8, 0_u8, 0_u8})
    WF::SpectrogramImage.color_of(1.0).should eq({255_u8, 255_u8, 242_u8})
  end
end
