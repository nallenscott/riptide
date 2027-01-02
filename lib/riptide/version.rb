# frozen_string_literal: true

module Riptide
  VERSION = "0.1.2"

  # The Ruby minors whose VM the tracer is written for, oldest first. riptide
  # installs on newer ones and stays off there, until someone checks the new VM.
  TRACED_RUBIES = %w[4.0 4.1].freeze
end
