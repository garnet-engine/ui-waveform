require "./spec_helper"

private def ops_of(model : WF::WaveformModel) : Array(Array(JSON::Any))
  model.take_operations
end

# A model over the sine document, 480 frames per pixel across 100 px.
private def synced_model(document = sine_document) : WF::WaveformModel
  model = WF::WaveformModel.new(width: 100.0)
  model.sync(document)
  model
end

describe WF::Viewport do
  it "maps frames and pixels, zooms around an anchor and clamps to the buffer" do
    viewport = WF::Viewport.new(100.0)
    viewport.total_frames = 10_000
    viewport.fit
    viewport.frames_per_pixel.should eq(100.0)
    viewport.frame_at(50.0).should eq(5000.0)
    viewport.zoom(4.0, 50.0)
    viewport.frames_per_pixel.should eq(25.0)
    viewport.frame_at(50.0).should eq(5000.0)
    viewport.visible_range.should eq({3750, 6250})
    viewport.scroll(1000.0)
    viewport.start.should eq(7500.0) # clamped: the last frame stays at the right edge
    viewport.zoom(0.001)
    viewport.frames_per_pixel.should eq(100.0)
    viewport.zoom(1e6)
    viewport.frames_per_pixel.should eq(WF::Viewport::MIN_FRAMES_PER_PIXEL)
  end

  it "reveals a frame with the least scroll and counts revisions" do
    viewport = WF::Viewport.new(100.0, 10.0)
    viewport.total_frames = 100_000
    before = viewport.revision
    viewport.reveal(500)
    viewport.revision.should eq(before)
    viewport.reveal(5_000, 10.0)
    viewport.x_of(5_000.0).should eq(90.0)
    viewport.revision.should be > before
    viewport.show_range(1_000, 2_000)
    viewport.start.should eq(1_000.0)
    viewport.frames_per_pixel.should eq(10.0)
  end
end

describe WF::WaveformModel do
  it "pulls the document only when its revision moves" do
    document = sine_document
    model = WF::WaveformModel.new(width: 100.0)
    model.sync(document).should be_true
    model.buffer.frames.should eq(48_000)
    model.viewport.frames_per_pixel.should eq(480.0)
    revision = model.revision
    model.sync(document).should be_false
    model.revision.should eq(revision)
    document.apply_json(JSON.parse(%([{"op": "add_marker", "id": "hit", "frame": 1200}])).as_a)
    model.sync(document).should be_true
    model.markers.map(&.id).should eq(["hit"])
    model.revision.should be > revision
  end

  it "selects by dragging, snapping both ends to zero crossings" do
    model = synced_model
    model.press(10.3)
    model.drag(30.7)
    model.release(30.7)
    selection = model.selection.should_not be_nil
    # A 100 Hz sine at 48 kHz crosses zero every 240 frames.
    (selection.start % 240).should eq(0)
    (selection.end % 240).should eq(0)
    selection.start.should be_close(10.3 * 480, 240)
    selection.end.should be_close(30.7 * 480, 240)
    model.pending_operations?.should be_false
  end

  it "seeks on a click and clears the selection" do
    model = synced_model
    model.selection = AE::FrameRange.new(0, 4800)
    model.press(50.0)
    model.release(51.0)
    model.selection.should be_nil
    model.take_seek.should eq(24_480)
    model.take_seek.should be_nil
  end

  it "extends the selection from its far edge" do
    model = synced_model
    model.selection = AE::FrameRange.new(4800, 9600)
    model.press(40.0, extend_selection: true)
    model.release(40.0)
    model.selection.should eq(AE::FrameRange.new(4800, 19_200))
  end

  it "moves a dragged marker and loop point with one queued operation each" do
    document = sine_document
    document.apply_json(JSON.parse(%([{"op": "add_marker", "id": "hit", "frame": 4800}, {"op": "set_loop", "start": 9600, "end": 24000}])).as_a)
    model = synced_model(document)
    model.press(10.0)
    model.drag_target.marker?.should be_true
    model.drag(20.0)
    model.dragging_handle?.should be_true
    model.release(20.0)
    model.press(50.0)
    model.drag_target.loop_end?.should be_true
    model.release(60.0)
    batches = ops_of(model)
    batches.size.should eq(2)
    batches.each { |batch| document.apply_json(batch) }
    model.sync(document)
    model.markers.first.frame.should eq(9600)
    model.loop.should eq(AE::LoopPoints.new(9600, 28_800))
  end

  it "cancels a drag without queuing anything" do
    document = sine_document
    document.apply_json(JSON.parse(%([{"op": "add_marker", "id": "hit", "frame": 4800}])).as_a)
    model = synced_model(document)
    model.press(10.0)
    model.drag(30.0)
    model.cancel_drag
    model.drag_target.none?.should be_true
    model.pending_operations?.should be_false
  end

  it "deletes the selection and keeps later markers, regions and the loop aligned" do
    document = sine_document
    document.apply_json(JSON.parse(%([{"op": "add_marker", "id": "before", "frame": 2400}, {"op": "add_marker", "id": "inside", "frame": 7200}, {"op": "add_marker", "id": "after", "frame": 24000}, {"op": "add_region", "id": "span", "start": 2400, "end": 12000}, {"op": "set_loop", "start": 14400, "end": 33600}])).as_a)
    model = synced_model(document)
    model.selection = AE::FrameRange.new(4800, 9600)
    model.delete_selection.should be_true
    model.selection.should be_nil
    batches = ops_of(model)
    batches.size.should eq(1)
    batches[0].first["op"].should eq("delete")
    document.apply_json(batches[0])
    model.sync(document)
    model.buffer.frames.should eq(43_200)
    model.markers.map { |marker| {marker.id, marker.frame} }.should eq([{"before", 2400}, {"after", 19_200}])
    model.regions.first.start.should eq(2400)
    model.regions.first.end.should eq(7200)
    model.loop.should eq(AE::LoopPoints.new(9600, 28_800))
    document.undo
    model.sync(document)
    model.markers.size.should eq(3)
  end

  it "trims to the selection, moving annotations to the new start" do
    document = sine_document
    document.apply_json(JSON.parse(%([{"op": "add_marker", "id": "early", "frame": 2400}, {"op": "add_marker", "id": "kept", "frame": 12000}, {"op": "set_loop", "start": 7200, "end": 40800}])).as_a)
    model = synced_model(document)
    model.selection = AE::FrameRange.new(4800, 24_000)
    model.trim_to_selection.should be_true
    ops_of(model).each { |batch| document.apply_json(batch) }
    model.sync(document)
    model.buffer.frames.should eq(19_200)
    model.markers.map { |marker| {marker.id, marker.frame} }.should eq([{"kept", 7200}])
    model.loop.should eq(AE::LoopPoints.new(2400, 19_200))
    model.selection.should eq(AE::FrameRange.new(0, 19_200))
  end

  it "cuts and pastes through the edit list's clipboard, shifting later markers" do
    document = sine_document
    document.apply_json(JSON.parse(%([{"op": "add_marker", "id": "end", "frame": 40800}])).as_a)
    model = synced_model(document)
    model.paste.should be_false
    model.selection = AE::FrameRange.new(0, 4800)
    model.cut_selection.should be_true
    # The host applies each frame's batches before the next command.
    ops_of(model).each { |batch| document.apply_json(batch) }
    model.sync(document)
    model.markers.first.frame.should eq(36_000)
    model.paste(9600).should be_true
    ops_of(model).each { |batch| document.apply_json(batch) }
    model.sync(document)
    model.buffer.frames.should eq(48_000)
    model.markers.first.frame.should eq(40_800)
  end

  it "queues range edits, fades, loops and markers as document operations" do
    document = sine_document
    model = synced_model(document)
    model.gain_selection(-6.0).should be_false
    model.selection = AE::FrameRange.new(4800, 9600)
    model.gain_selection(-6.0).should be_true
    model.normalize_selection.should be_true
    model.silence_selection.should be_true
    model.reverse_selection.should be_true
    model.invert_selection.should be_true
    model.fade_in_selection(AE::FadeCurve::SCurve).should be_true
    model.fade_out_selection.should be_true
    model.loop_selection.should be_true
    id = model.add_marker(1000, "Hit")
    batches = ops_of(model)
    batches.map(&.first["op"].as_s).should eq(%w[gain normalize silence reverse invert fade_in fade_out set_loop add_marker])
    batches.each { |batch| document.apply_json(batch) }
    model.sync(document)
    model.loop.should eq(AE::LoopPoints.new(4800, 9600))
    marker = model.markers.find! { |entry| entry.id == id }
    marker.name.should eq("Hit")
    (marker.frame % 240).should eq(0)
    model.remove_marker(id).should be_true
    model.remove_marker("nope").should be_false
    model.clear_loop.should be_true
    ops_of(model).each { |batch| document.apply_json(batch) }
    model.sync(document)
    model.markers.should be_empty
    model.loop.should be_nil
  end

  it "does not snap when snapping is off, and keeps the playhead in view when following" do
    model = synced_model
    model.snap_to_zero = false
    model.snap(1000).should eq(1000)
    model.snap_to_zero = true
    model.snap(1000).should eq(960)
    model.viewport.zoom(10.0, 0.0)
    model.follow_playhead = true
    model.playhead = 40_000
    model.viewport.visible_range[0].should be <= 40_000
    model.viewport.visible_range[1].should be >= 40_000
  end

  it "passes undo and redo to the host" do
    model = synced_model
    model.request(WF::WaveformModel::Request::Undo)
    model.take_requests.should eq([WF::WaveformModel::Request::Undo])
    model.take_requests.should be_empty
  end

  it "keeps separate models independent" do
    first = synced_model
    second = synced_model
    first.selection = AE::FrameRange.new(0, 100)
    first.add_marker(0)
    second.selection.should be_nil
    second.pending_operations?.should be_false
    second.add_marker(0).should eq("marker-1")
  end
end
