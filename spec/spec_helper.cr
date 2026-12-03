require "spec"
require "garnet-ui/testing"
require "../src/garnet-ui-waveform"

alias WF = Garnet::UI::Waveform
alias AE = Garnet::AudioEdit

module SpecSignals
  # A *frequency* Hz sine of *frames* frames at *rate*, *amplitude* peak.
  def self.sine(frequency : Float64, frames : Int32, rate : Int32 = 48_000, amplitude : Float64 = 0.5,
                channels : Int32 = 1) : AE::SampleBuffer
    samples = Slice(Float32).new(frames * channels)
    frames.times do |frame|
      value = (amplitude * ::Math.sin(2 * ::Math::PI * frequency * frame / rate)).to_f32
      channels.times { |channel| samples[frame * channels + channel] = value }
    end
    AE::SampleBuffer.from_interleaved(samples, channels, rate)
  end
end

# A blank document whose render is a 100 Hz sine of 48,000 frames.
def sine_document : AE::EditDocument
  takes = {} of String => AE::SampleBuffer
  takes["tone"] = SpecSignals.sine(100.0, 48_000)
  renderer = AE::Renderer.new(".", ->(file : String) { takes[file] })
  document = AE::EditDocument.blank(48_000, 1, renderer)
  document.apply_json(JSON.parse(%([{"op": "add_take", "name": "tone", "file": "tone"}, {"op": "insert_take", "take": "tone"}])).as_a)
  document
end
