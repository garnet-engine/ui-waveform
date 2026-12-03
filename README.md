# garnet-ui-waveform

A waveform and spectrogram editing widget for Garnet UI, built on
`garnet-audio-edit`. Sound Lab, Music, Narrative and Localization use it to
show and edit recordings.

- **Waveform** drawn from exact min/max/RMS columns (one per pixel, from
  audio-edit's `PeakPyramid`, so any zoom costs O(log n) per column).
  Zoomed in past one frame per pixel, it draws a line through the samples,
  and at about six pixels per frame it adds a dot on each sample.
- **Spectrogram** of the visible range on a log frequency axis, alone or
  split under the waveform.
- **Selection, markers, regions and loop points**, with zero-crossing
  snapping. You can drag the selection edges, markers and loop points.
- **A host-driven playhead.** The host sets `model.playhead` each frame
  from its player. Clicks and arrow keys ask the host to seek.
- **Operations, not mutations.** Every gesture or command queues a batch of
  `garnet-audio-edit` JSON operations. The host applies them to its
  `EditDocument`, so undo, validation and agents see the same edits.

```yaml
dependencies:
  garnet-ui-waveform:
    github: garnet-engine/ui-waveform
    branch: main
```

## Use

```crystal
require "garnet-ui-waveform"
alias WF = Garnet::UI::Waveform

model = WF::WaveformModel.new
view = WF::WaveformView.new(model, mode: WF::DisplayMode::Split)
parent << view.entity

# Every frame:
model.take_operations.each { |batch| document.apply_json(batch) }
model.take_requests.each { |request| request.undo? ? document.undo : document.redo }
model.take_seek.try { |frame| player.seek(frame) }
model.playhead = player.playing? ? player.frame : nil
model.sync(document) # pulls the render, markers, regions and loop if the revision moved
view.sync            # rebuilds the overlay nodes if the model changed
```

Reactivity is pull-based. `WaveformModel#sync` compares
`EditDocument#revision` with the last one it saw. `model.revision`
advances when anything drawn changes, including the viewport. The view
rebuilds its overlays only when that revision changes.

## Model

`WaveformModel` holds all the state and behavior and needs no window, so
it can be tested and scripted headless.

- `viewport`: a `Viewport` with `zoom(factor, anchor_x)`, `scroll`, `fit`,
  `show_range` and `reveal`. You can zoom in to 64 pixels per frame.
- `selection`, `select_all`, and `snap(frame)`, which finds the nearest zero
  crossing within a few pixels (`snap_to_zero?`). The buffer ends always
  count as snap points.
- Gestures: `press(x, extend_selection)`, `drag(x)`, `release(x)`,
  `cancel_drag` and `scrub(x)`. A press near a marker, loop point or
  selection edge (within 5 px) grabs it. A drag elsewhere selects. A click
  seeks.
- Commands: `delete_selection`, `cut_selection`, `copy_selection`, `paste`,
  `trim_to_selection`, `silence_selection`, `reverse_selection`,
  `invert_selection`, `gain_selection(db)`, `normalize_selection(peak_db)`,
  `fade_in_selection(curve)`, `fade_out_selection(curve)`,
  `loop_selection`, `clear_loop`, `add_marker(frame, name)` and
  `remove_marker(id)`.
- Outboxes: `take_operations` (batches of ops), `take_seek` and
  `take_requests` (undo and redo).

Markers, regions and loop points are positions in the rendered output, and
audio-edit's ops don't move them. So commands that remove or insert audio
(`delete`, `cut`, `paste` and `trim`) add the marker, region and loop
updates to the same batch, which undo restores together. Each command
works from the last synced state, so apply a frame's batches before
issuing the next command.

## View

`WaveformView.new(model, palette:, mode:, spectrogram_rows:)` is one
focusable panel.

- Drag to select. Shift-drag (set `extend_selection?` while Shift is held)
  extends the selection.
- The wheel scrolls. With `zoom_modifier?` set, it zooms around the
  pointer.
- Keys: ←/→ move the playhead (with Shift, by a screen); Home/End;
  Delete/Backspace; Select All; Escape; Page Up/Down zoom; Undo/Redo.
- Copy and Cut put `{"start", "end", "sample_rate"}` on the clipboard.
- Typing `m` adds a marker and `l` loops the selection.

Test ids: `waveform`, `waveform-selection`, `waveform-playhead`,
`waveform-loop-start`, `waveform-loop-end`, `waveform-marker:<id>` and
`waveform-region:<id>`. Each overlay is a child node whose accessibility
bounds match where it is drawn, and whose label is the marker or region
name. The specs drive everything through `UI::TestDriver`.

`Geometry` (lanes, columns, sample points) and `SpectrogramImage` (an RGBA
image of the visible STFT) produce plain data that the view paints.

The view draws no text, so it needs no font. Marker and region names are
in the semantics labels. A host that wants a time ruler or labels draws
them alongside, using `model.viewport` to map frames to pixels.

## No global state

Everything lives on `WaveformModel` and `WaveformView` instances. Two
views in one process share nothing.

## Development

```sh
shards install
crystal spec
```
