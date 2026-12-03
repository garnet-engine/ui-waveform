module Garnet::UI::Waveform
  # Headless state and behavior of a waveform editor: what is shown, what
  # is selected, how pointer gestures and commands turn into `audio-edit`
  # document operations. The widget (`WaveformView`) only draws this and
  # forwards input, so everything here is testable without a window.
  #
  # Reactivity is pull-based. The host calls `#sync(document)` (and sets
  # `#playhead`) every frame; the model copies the document's render,
  # markers, regions and loop only when `EditDocument#revision` changed, and
  # bumps its own `#revision` whenever anything visible changed, which is
  # what the view checks before redrawing.
  #
  # Edits are never applied here. Gestures and commands queue batches of
  # JSON operations that the host takes with `#take_operations` and applies
  # with `EditDocument#apply_json` (or `garnet asset apply`, or MCP), so
  # undo, validation and agents all see the same edits. Selection, zoom
  # and the playhead are view state, not document state.
  class WaveformModel
    # What a pointer drag is moving.
    enum DragTarget
      None
      Selection
      SelectionStart
      SelectionEnd
      Marker
      LoopStart
      LoopEnd
      Scrub
    end

    # Things only the host can do, queued for it to take with `#take_requests`.
    enum Request
      Undo
      Redo
    end

    # Pixels within which a press grabs a marker, loop point or selection edge.
    HANDLE_PIXELS = 5.0
    # Pixels a press must move before it counts as a drag rather than a click.
    DRAG_PIXELS = 3.0

    getter viewport : Viewport
    getter buffer : AE::SampleBuffer
    getter selection : AE::FrameRange?
    getter markers : Array(AE::Marker) = [] of AE::Marker
    getter regions : Array(AE::Region) = [] of AE::Region
    getter loop : AE::LoopPoints?
    getter playhead : Int32?
    # A frame the user clicked or scrubbed to; the host seeks its player
    # there and clears it with `#take_seek`.
    getter seek_request : Int32?
    # Snap edits, markers and loop points to zero crossings.
    property? snap_to_zero : Bool = true
    # Keep the playhead in view while it moves.
    property? follow_playhead : Bool = false
    getter drag_target : DragTarget = DragTarget::None
    getter dragged_marker : String?
    # Frame the drag currently points at (snapped), for drawing the preview.
    getter drag_frame : Int32?

    @revision = 0_u64
    @document_revision : UInt64? = nil
    @pyramid : AE::PeakPyramid?
    @pending = [] of Array(JSON::Any)
    @anchor = 0
    @press_x = 0.0
    @moved = false
    @marker_counter = 0
    @clipboard_length : Int32? = nil
    @requests = [] of Request

    def initialize(@buffer : AE::SampleBuffer = AE::SampleBuffer.new(1, 48_000), width : Float64 = 800.0)
      @viewport = Viewport.new(width)
      @viewport.total_frames = @buffer.frames
      @viewport.fit
    end

    # Advances whenever anything drawn changes (including the viewport).
    def revision : UInt64
      @revision &+ @viewport.revision
    end

    # Pulls the document's state if its revision moved. Returns whether
    # anything changed.
    def sync(document : AE::EditDocument) : Bool
      return false if @document_revision == document.revision
      @document_revision = document.revision
      self.buffer = document.render
      @markers = document.markers.dup
      @regions = document.regions.dup
      @loop = document.loop
      @revision += 1
      true
    end

    # Shows *buffer* directly (without a document).
    def buffer=(buffer : AE::SampleBuffer) : Nil
      return if buffer.same?(@buffer)
      first_fill = @buffer.empty?
      @buffer = buffer
      @pyramid = nil
      @viewport.total_frames = buffer.frames
      @viewport.fit if first_fill
      if (selection = @selection) && selection.end > buffer.frames
        @selection = selection.start < buffer.frames ? AE::FrameRange.new(selection.start, buffer.frames) : nil
      end
      @revision += 1
    end

    def markers=(@markers : Array(AE::Marker)) : Nil
      @revision += 1
    end

    def loop=(@loop : AE::LoopPoints?) : Nil
      @revision += 1
    end

    def regions=(@regions : Array(AE::Region)) : Nil
      @revision += 1
    end

    # The peak pyramid of the current buffer, rebuilt lazily after it changes.
    def pyramid : AE::PeakPyramid
      @pyramid ||= AE::PeakPyramid.new(@buffer)
    end

    # Sets the host's play position (nil when stopped).
    def playhead=(frame : Int32?) : Nil
      return if frame == @playhead
      @playhead = frame
      if follow_playhead? && frame
        @viewport.reveal(frame, @viewport.width * 0.1)
      end
      @revision += 1
    end

    # Asks the host to move its player to *frame*.
    def request_seek(frame : Int32) : Nil
      @seek_request = frame.clamp(0, @buffer.frames)
      @revision += 1
    end

    def take_seek : Int32?
      request = @seek_request
      @seek_request = nil
      request
    end

    def selection=(range : AE::FrameRange?) : Nil
      range = range.try { |value| clamp_range(value.start, value.end) }
      range = nil if range && range.length <= 0
      return if range == @selection
      @selection = range
      @revision += 1
    end

    def select_all : Nil
      self.selection = AE::FrameRange.new(0, @buffer.frames)
    end

    # Queued operation batches, oldest first; the queue empties.
    def take_operations : Array(Array(JSON::Any))
      batches = @pending
      @pending = [] of Array(JSON::Any)
      batches
    end

    def pending_operations? : Bool
      !@pending.empty?
    end

    # *frame* moved to the nearest zero crossing when snapping is on. The
    # search window grows with zoom so snapping stays within a few pixels.
    def snap(frame : Int32) : Int32
      frame = frame.clamp(0, @buffer.frames)
      return frame if !snap_to_zero? || frame >= @buffer.frames || @buffer.empty?
      window = {(@viewport.frames_per_pixel * HANDLE_PIXELS).ceil.to_i, 32}.max
      window = {window, @buffer.sample_rate // 50}.min
      found = AE::Analysis.nearest_zero_crossing(@buffer, frame, window)
      # The buffer's ends are always clean edit points.
      {found, 0, @buffer.frames}.min_by do |candidate|
        candidate == found || (candidate - frame).abs <= window ? (candidate - frame).abs : Int32::MAX
      end
    end

    # --- Pointer gestures (x in pixels from the view's left edge) ---

    def press(x : Float64, extend_selection : Bool = false) : Nil
      @press_x = x
      @moved = false
      frame = frame_at(x)
      @dragged_marker = nil
      @drag_target = if extend_selection && (selection = @selection)
                       @anchor = (frame - selection.start).abs < (frame - selection.end).abs ? selection.end : selection.start
                       DragTarget::Selection
                     else
                       grab(x, frame)
                     end
      @drag_frame = frame
      if extend_selection
        @moved = true
        drag(x)
      end
      @revision += 1
    end

    def drag(x : Float64) : Nil
      return if @drag_target.none?
      @moved ||= (x - @press_x).abs >= DRAG_PIXELS
      return unless @moved || @drag_target.selection?
      frame = frame_at(x)
      case @drag_target
      when .selection?
        self.selection = AE::FrameRange.new({@anchor, frame}.min, {@anchor, frame}.max) if @moved
      when .selection_start?, .selection_end?
        if selection = @selection
          other = @drag_target.selection_start? ? selection.end : selection.start
          self.selection = AE::FrameRange.new({other, frame}.min, {other, frame}.max)
        end
      when .scrub?
        @seek_request = frame
      end
      @drag_frame = frame
      @revision += 1
    end

    def release(x : Float64) : Nil
      drag(x)
      frame = frame_at(x)
      case @drag_target
      when .selection?
        release_selection(frame)
      when .selection_start?, .selection_end?
        if @moved && (selection = @selection)
          self.selection = AE::FrameRange.new(snap(selection.start), snap(selection.end))
        end
      when .marker?, .loop_start?, .loop_end?
        release_handle(frame) if @moved
      end
      @drag_target = DragTarget::None
      @dragged_marker = nil
      @drag_frame = nil
      @revision += 1
    end

    # Whether a drag is moving a marker or loop point (drawn as a preview
    # until release queues the edit).
    def dragging_handle? : Bool
      @moved && (@drag_target.marker? || @drag_target.loop_start? || @drag_target.loop_end?)
    end

    # Abandons the current drag without queuing anything.
    def cancel_drag : Nil
      return if @drag_target.none?
      @drag_target = DragTarget::None
      @dragged_marker = nil
      @drag_frame = nil
      @revision += 1
    end

    # Starts scrubbing from *x* (for example, on the ruler).
    def scrub(x : Float64) : Nil
      @drag_target = DragTarget::Scrub
      @press_x = x
      @moved = true
      @seek_request = frame_at(x)
      @revision += 1
    end

    # --- Commands (each queues one undoable batch) ---

    # Removes the selection, moving later markers, regions and the loop back.
    def delete_selection : Bool
      remove_selection("delete")
    end

    # Cuts the selection into the edit list's clipboard.
    def cut_selection : Bool
      remove_selection("cut")
    end

    def copy_selection : Bool
      range = edit_range || return false
      queue([op("copy", start: range.start.to_i64, end: range.end.to_i64)])
      @clipboard_length = range.length
      true
    end

    # Pastes the edit list's clipboard at *at* (default: the selection
    # start, else the playhead, else 0), moving later markers, regions and
    # the loop by its length. False when nothing was cut or copied here.
    def paste(at : Int32? = nil) : Bool
      length = @clipboard_length || return false
      at = snap(at || @selection.try(&.start) || @playhead || 0)
      queue([op("paste", at: at.to_i64)] + shift_annotations(at, 0, length))
      true
    end

    # Asks the host to undo or redo the document.
    def request(request : Request) : Nil
      @requests << request
      @revision += 1
    end

    def take_requests : Array(Request)
      requests = @requests
      @requests = [] of Request
      requests
    end

    def silence_selection : Bool
      range_op("silence")
    end

    def reverse_selection : Bool
      range_op("reverse")
    end

    def invert_selection : Bool
      range_op("invert")
    end

    def gain_selection(db : Float64) : Bool
      range_op("gain", db: db)
    end

    def normalize_selection(peak_db : Float64 = -1.0) : Bool
      range_op("normalize", peak_db: peak_db)
    end

    def fade_in_selection(curve : AE::FadeCurve = AE::FadeCurve::Linear) : Bool
      range = edit_range || return false
      queue([op("fade_in", start: range.start.to_i64, length: range.length.to_i64, curve: curve.json_name)])
      true
    end

    def fade_out_selection(curve : AE::FadeCurve = AE::FadeCurve::Linear) : Bool
      range = edit_range || return false
      queue([op("fade_out", end: range.end.to_i64, length: range.length.to_i64, curve: curve.json_name)])
      true
    end

    # Keeps only the selection, moving annotations to match.
    def trim_to_selection : Bool
      range = edit_range || return false
      ops = [op("trim", start: range.start.to_i64, end: range.end.to_i64)]
      ops.concat(shift_annotations(range.end, @buffer.frames - range.end, 0))
      ops.concat(shift_annotations(0, range.start, 0, base: ops))
      queue(ops)
      self.selection = AE::FrameRange.new(0, range.length)
      true
    end

    # Sets the loop to the selection (snapped).
    def loop_selection : Bool
      range = edit_range || return false
      queue([op("set_loop", start: range.start.to_i64, end: range.end.to_i64)])
      true
    end

    def clear_loop : Bool
      return false unless @loop
      queue([op("clear_loop")])
      true
    end

    # Adds a marker at *frame* (snapped) and returns its id.
    def add_marker(frame : Int32, name : String? = nil) : String
      id = next_marker_id
      queue([op("add_marker", id: id, frame: snap(frame).to_i64, name: name)])
      id
    end

    def remove_marker(id : String) : Bool
      return false unless @markers.any? { |marker| marker.id == id }
      queue([op("remove_marker", id: id)])
      true
    end

    def frame_at(x : Float64) : Int32
      @viewport.frame_at(x).round.clamp(0.0, @buffer.frames.to_f64).to_i
    end

    def x_of(frame : Int32) : Float64
      @viewport.x_of(frame.to_f64)
    end

    private def grab(x : Float64, frame : Int32) : DragTarget
      nearest = nil
      best = HANDLE_PIXELS
      consider = ->(target : DragTarget, at : Int32, marker : String?) do
        distance = (x_of(at) - x).abs
        if distance <= best
          best = distance
          nearest = {target, marker}
        end
      end
      @markers.each { |marker| consider.call(DragTarget::Marker, marker.frame, marker.id) }
      if loop = @loop
        consider.call(DragTarget::LoopStart, loop.start, nil)
        consider.call(DragTarget::LoopEnd, loop.end, nil)
      end
      if selection = @selection
        consider.call(DragTarget::SelectionStart, selection.start, nil)
        consider.call(DragTarget::SelectionEnd, selection.end, nil)
      end
      if found = nearest
        @dragged_marker = found[1]
        return found[0]
      end
      @anchor = snap(frame)
      DragTarget::Selection
    end

    private def release_selection(frame : Int32) : Nil
      if @moved
        @selection.try { |range| self.selection = AE::FrameRange.new(snap(range.start), snap(range.end)) }
      else
        self.selection = nil
        @seek_request = frame
      end
    end

    # Queues the move of the dragged marker or loop point to *frame*.
    private def release_handle(frame : Int32) : Nil
      if @drag_target.marker?
        @dragged_marker.try { |id| queue([op("set_marker", id: id, frame: snap(frame).to_i64)]) }
      elsif loop = @loop
        start = @drag_target.loop_start? ? frame : loop.start
        finish = @drag_target.loop_end? ? frame : loop.end
        start, finish = finish, start if finish < start
        queue([op("set_loop", start: snap(start).to_i64, end: snap(finish).to_i64)]) if finish > start
      end
    end

    private def edit_range : AE::FrameRange?
      selection = @selection || return
      range = AE::FrameRange.new(snap(selection.start), snap(selection.end))
      range.length > 0 ? range : nil
    end

    private def range_op(kind : String, **fields) : Bool
      range = edit_range || return false
      queue([op(kind, **fields, start: range.start.to_i64, end: range.end.to_i64)])
      true
    end

    private def remove_selection(name : String) : Bool
      range = edit_range || return false
      @clipboard_length = range.length if name == "cut"
      queue([op(name, start: range.start.to_i64, end: range.end.to_i64)] + shift_annotations(range.start, range.length, 0))
      self.selection = nil
      true
    end

    # Operations that keep annotations aligned when *removed* frames at
    # *at* are replaced by *inserted* frames: later positions move by the
    # difference, markers inside the removed span are deleted, and ranges
    # are clamped. *base* is earlier ops in the same batch whose marker
    # changes must be accounted for.
    private def shift_annotations(at : Int32, removed : Int32, inserted : Int32,
                                  base : Array(JSON::Any) = [] of JSON::Any) : Array(JSON::Any)
      markers = current_markers(base)
      regions = current_regions(base)
      loop = current_loop(base)
      delta = inserted - removed
      ops = [] of JSON::Any
      shift = ->(frame : Int32) { frame >= at + removed ? frame + delta : (frame > at ? at : frame) }
      markers.each do |marker|
        if removed > 0 && at <= marker.frame < at + removed
          ops << op("remove_marker", id: marker.id)
        elsif (moved = shift.call(marker.frame)) != marker.frame
          ops << op("set_marker", id: marker.id, frame: moved.to_i64)
        end
      end
      regions.each do |region|
        start, finish = shift.call(region.start), shift.call(region.end)
        if finish <= start
          ops << op("remove_region", id: region.id)
        elsif {start, finish} != {region.start, region.end}
          ops << op("set_region", id: region.id, start: start.to_i64, end: finish.to_i64)
        end
      end
      if loop
        start, finish = shift.call(loop.start), shift.call(loop.end)
        if finish <= start
          ops << op("clear_loop")
        elsif {start, finish} != {loop.start, loop.end}
          ops << op("set_loop", start: start.to_i64, end: finish.to_i64)
        end
      end
      ops
    end

    private def current_markers(base : Array(JSON::Any)) : Array(AE::Marker)
      markers = @markers.dup
      base.each do |operation|
        case operation["op"].as_s
        when "remove_marker" then markers.reject! { |marker| marker.id == operation["id"].as_s }
        when "set_marker"
          markers.map! { |marker| marker.id == operation["id"].as_s ? AE::Marker.new(marker.id, operation["frame"].as_i, marker.name) : marker }
        end
      end
      markers
    end

    private def current_regions(base : Array(JSON::Any)) : Array(AE::Region)
      regions = @regions.dup
      base.each do |operation|
        case operation["op"].as_s
        when "remove_region" then regions.reject! { |region| region.id == operation["id"].as_s }
        when "set_region"
          regions.map! { |region| region.id == operation["id"].as_s ? AE::Region.new(region.id, operation["start"].as_i, operation["end"].as_i, region.name) : region }
        end
      end
      regions
    end

    private def current_loop(base : Array(JSON::Any)) : AE::LoopPoints?
      loop = @loop
      base.each do |operation|
        case operation["op"].as_s
        when "clear_loop" then loop = nil
        when "set_loop"   then loop = AE::LoopPoints.new(operation["start"].as_i, operation["end"].as_i)
        end
      end
      loop
    end

    private def clamp_range(start : Int32, finish : Int32) : AE::FrameRange
      AE::FrameRange.new(start.clamp(0, @buffer.frames), finish.clamp(0, @buffer.frames))
    end

    private def next_marker_id : String
      loop do
        @marker_counter += 1
        id = "marker-#{@marker_counter}"
        return id unless @markers.any? { |marker| marker.id == id }
      end
    end

    private def queue(ops : Array(JSON::Any)) : Nil
      @pending << ops
      @revision += 1
    end

    private def op(kind : String, **fields) : JSON::Any
      hash = {"op" => JSON::Any.new(kind)}
      fields.each do |key, value|
        next if value.nil?
        hash[key.to_s] = JSON::Any.new(value)
      end
      JSON::Any.new(hash)
    end
  end
end
