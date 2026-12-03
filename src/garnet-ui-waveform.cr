require "json"
require "garnet-ui"
require "garnet-audio-edit"

module Garnet::UI::Waveform
  alias AE = Garnet::AudioEdit
end

require "./garnet-ui-waveform/viewport"
require "./garnet-ui-waveform/model"
require "./garnet-ui-waveform/geometry"
require "./garnet-ui-waveform/spectrogram_image"
require "./garnet-ui-waveform/waveform_view"
