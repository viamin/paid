# frozen_string_literal: true

require "fiddle/import"

module Paid
  module WorkerAdmission
    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    module Pidfd
      extend Fiddle::Importer
      begin
        dlload Fiddle::Handle::DEFAULT
        extern "int pidfd_open(int, unsigned int)"
        extern "int pidfd_send_signal(int, int, void*, unsigned int)"
      rescue Fiddle::DLError
        raise AdmissionError, "Linux pidfd support is unavailable"
      end

      def self.open(pid)
        descriptor = pidfd_open(pid, 0)
        raise SystemCallError.new("pidfd_open", Fiddle.last_error) if descriptor.negative?

        IO.for_fd(descriptor)
      end

      def self.send_signal(handle, signal)
        result = pidfd_send_signal(handle.fileno, Signal.list.fetch(signal), nil, 0)
        raise SystemCallError.new("pidfd_send_signal", Fiddle.last_error) if result.negative?
      end

      def self.wait_for_exit(handle)
        [ [ 5, "TERM" ], [ 0.1, "KILL" ], [ 1, nil ] ].each do |timeout, signal|
          return if IO.select([ handle ], nil, nil, timeout)
          break unless signal

          send_signal(handle, signal)
        end
        raise AdmissionError, "controller exit remains unknown; admission requires recovery"
      end
    end
  end
end
