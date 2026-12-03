require "./spec_helper"

# A driven waveform view over the sine document, 400 px wide (120 frames
# per pixel).
private class Harness
  getter document : AE::EditDocument
  getter model : WF::WaveformModel
  getter view : WF::WaveformView
  getter driver : Garnet::UI::TestDriver

  def initialize(@document = sine_document, mode = WF::DisplayMode::Waveform)
    @model = WF::WaveformModel.new
    @model.sync(@document)
    @view = WF::WaveformView.new(@model, mode: mode, spectrogram_rows: 32)
    @driver = Garnet::UI::TestDriver.new(@view.entity, 400_f32, 120_f32)
    frame # paint once so the model knows the view's width
    @model.viewport.fit
    frame
  end

  # One host frame: apply queued edits, pull the document, sync and paint.
  def frame : Nil
    model.take_operations.each { |batch| document.apply_json(batch) }
    model.take_requests.each { |request| request.undo? ? document.undo : document.redo }
    model.sync(document)
    driver.refresh
  end

  def node(test_id : String) : Garnet::UI::AccessibilityNode?
    driver.frame.accessibility.find { |entry| entry.test_id == test_id }
  end

  def at(x : Number, y : Number = 60) : Tuple(Float32, Float32)
    root = node("waveform") || raise "No waveform"
    {root.bounds.x + x.to_f32, root.bounds.y + y.to_f32}
  end

  def drag(from : Number, to : Number) : Nil
    driver.router.move(*at(from))
    driver.router.down
    driver.router.move(*at((from + to) / 2))
    driver.router.move(*at(to))
    driver.router.up
    frame
  end

  # Presses *key* with *modifiers* as a host routes it.
  def press(key : Garnet::Input::Key, modifiers : Garnet::Input::Modifiers = Garnet::Input::Modifiers::None) : Bool
    handled = driver.press(key, modifiers)
    frame
    handled
  end

  def close : Nil
    driver.close
  end
end

describe WF::WaveformView do
  it "exposes the waveform and selects by dragging, with the selection overlay where it is drawn" do
    harness = Harness.new
    harness.model.viewport.width.should eq(400.0)
    harness.model.viewport.frames_per_pixel.should eq(120.0)
    harness.node("waveform").should_not be_nil
    harness.node("waveform-selection").should be_nil
    harness.driver.router.move(*harness.at(100))
    harness.driver.router.down
    harness.frame
    harness.driver.router.key(Garnet::UI::KeyStroke.new(:escape))
    harness.driver.router.move(*harness.at(200))
    harness.driver.router.up
    harness.frame
    selection = harness.model.selection.should_not be_nil
    selection.start.should eq(12_000)
    selection.end.should eq(24_000)
    overlay = harness.node("waveform-selection").should_not be_nil
    root = harness.node("waveform").should_not be_nil
    (overlay.bounds.x - root.bounds.x).should be_close(100, 0.5)
    overlay.bounds.width.should be_close(100, 0.5)
    harness.close
  end

  it "seeks on a click, and moves the requested position with the arrow keys" do
    harness = Harness.new
    harness.driver.pointer_click(*harness.at(50))
    harness.frame
    harness.model.take_seek.should eq(6000)
    harness.press(:right).should be_true
    harness.model.seek_request.should eq(1200)
    harness.model.playhead = 6000
    harness.press(:right).should be_true
    harness.model.seek_request.should eq(2400)
    harness.model.take_seek
    harness.press(:end).should be_true
    harness.model.take_seek.should eq(48_000)
    harness.frame
    playhead = harness.node("waveform-playhead").should_not be_nil
    root = harness.node("waveform").should_not be_nil
    (playhead.bounds.x - root.bounds.x).should be_close(49, 0.5)
    harness.close
  end

  it "deletes the selection with a key and passes undo to the host" do
    harness = Harness.new
    harness.drag(100, 200)
    harness.press(:delete).should be_true
    harness.document.render.frames.should eq(36_000)
    harness.model.selection.should be_nil
    harness.press(:z, Garnet::UI.primary_modifier).should be_true
    harness.document.render.frames.should eq(48_000)
    harness.press(:z, Garnet::UI.primary_modifier | Garnet::Input::Modifiers::Shift).should be_true
    harness.document.render.frames.should eq(36_000)
    harness.press(:delete).should be_false
    # Keys the view doesn't use are left to the application.
    harness.press(:s, Garnet::UI.primary_modifier).should be_false
    harness.driver.router.editing_text?.should be_false
    harness.close
  end

  it "adds markers and loops by typing, exposes them by id and drags them" do
    harness = Harness.new
    harness.drag(100, 200)
    harness.press(:l).should be_true
    harness.frame
    harness.document.loop.should eq(AE::LoopPoints.new(12_000, 24_000))
    harness.node("waveform-loop-start").should_not be_nil
    harness.node("waveform-loop-end").should_not be_nil
    harness.press(:escape).should be_true
    harness.press(:m).should be_true
    harness.frame
    id = harness.document.markers.first.id
    harness.document.markers.first.frame.should eq(0)
    marker = harness.node("waveform-marker:#{id}").should_not be_nil
    marker.label.should eq(id)
    harness.drag(1, 300)
    harness.document.markers.first.frame.should eq(36_000)
    harness.drag(200, 250)
    harness.document.loop.should eq(AE::LoopPoints.new(12_000, 30_000))
    harness.close
  end

  it "copies and cuts the selection as a JSON range" do
    harness = Harness.new
    harness.drag(100, 200)
    copied = nil
    harness.driver.router.copy_text { |text| copied = text }.should be_true
    copied.should eq(%({"start":12000,"end":24000,"sample_rate":48000}))
    harness.frame
    harness.document.state.edits.last["op"].should eq("copy")
    harness.driver.router.cut_text { |_text| }.should be_true
    harness.frame
    harness.document.render.frames.should eq(36_000)
    harness.close
  end

  it "scrolls with the wheel and zooms around the pointer with the modifier or page keys" do
    harness = Harness.new
    harness.press(:page_up).should be_false # not focused yet
    harness.driver.pointer_click(*harness.at(100))
    harness.frame
    harness.press(:page_up).should be_true
    harness.model.viewport.frames_per_pixel.should eq(60.0)
    harness.driver.router.wheel(*harness.at(100), 40_f32)
    harness.frame
    harness.model.viewport.start.should be > 0
    harness.driver.router.modifiers = Garnet::UI.primary_modifier
    harness.driver.router.move(*harness.at(100))
    anchor = harness.model.viewport.frame_at(100.0)
    harness.driver.router.wheel(*harness.at(100), -100_f32)
    harness.frame
    harness.model.viewport.frames_per_pixel.should be < 60.0
    harness.model.viewport.frame_at(100.0).should be_close(anchor, 1.0)
    harness.close
  end

  it "shows regions, and paints samples, dots and the spectrogram without errors" do
    document = sine_document
    document.apply_json(JSON.parse(%([{"op": "add_region", "id": "body", "start": 2400, "end": 9600, "name": "Body"}])).as_a)
    harness = Harness.new(document, WF::DisplayMode::Split)
    region = harness.node("waveform-region:body").should_not be_nil
    region.label.should eq("Body")
    harness.model.viewport.show_range(1000, 1040)
    harness.frame
    WF::Geometry.sample_dots?(harness.model.viewport).should be_true
    harness.view.mode = WF::DisplayMode::Spectrogram
    harness.frame
    harness.close
  end
end
