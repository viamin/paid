#!/usr/bin/env ruby
# frozen_string_literal: true

require "optparse"
require "rbconfig"
require "shellwords"
require_relative "worker_admission_drain"

module Paid
  module WorkerAdmission
    # @spec TEMPORAL-ORCHESTRATION-021
    class Controller
      def self.run(arguments, input: $stdin, output: $stdout)
        new(input, output).run(arguments)
      end

      def initialize(input, output)
        @input = input
        @output = output
      end

      def run(arguments)
        options = parse(arguments.dup)
        @recovery = recovery_command(arguments, options[:mode])
        @drain = Drain.new(options.fetch(:workspace), options[:roles], options.fetch(:target_revision), options[:processes],
          stopped: options[:stopped], gate_paths: options[:gates])
        timeout = options.fetch(:timeout)
        if options[:mode] == "retire"
          emit(@drain.retire(timeout))
          return 0
        end
        acknowledgement = options[:mode] == "recover" ? @drain.recover(timeout) : @drain.acquire(timeout)
        emit(acknowledgement.merge(status: "acknowledged"))
        handle_commands(options.fetch(:target_revision))
        @drain.close
        finish_handshake if options[:finish_handshake]
        0
      rescue AdmissionError, SystemCallError, ArgumentError, KeyError, TypeError, JSON::ParserError, IOError, SignalException => error
        defer(error)
      ensure
        @drain&.close
      end

      private

      def parse(arguments)
        options = { roles: {}, processes: {}, mode: "drain", stopped: false }
        parser = OptionParser.new do |cli|
          cli.on("--workspace PATH") { |value| options[:workspace] = value }
          cli.on("--role ROLE=PATH") { |value| add_role(options[:roles], value) }
          cli.on("--process ROLE=PID:TICKS") do |value|
            role, identity = split_role(options[:processes], value)
            pid, ticks = identity.split(":", -1)
            raise AdmissionError, "invalid supervisor process argument" unless identity.match?(/\A\d+:\d+\z/)

            options[:processes][role] = { "pid" => Integer(pid, 10), "start_ticks" => Integer(ticks, 10) }
          end
          cli.on("--gate PATH") { |value| (options[:gates] ||= []) << value }
          cli.on("--target-revision SHA") { |value| options[:target_revision] = value }
          cli.on("--timeout SECONDS", Float) { |value| options[:timeout] = value }
          cli.on("--mode MODE", %w[drain recover retire]) { |value| options[:mode] = value }
          cli.on("--stopped") { options[:stopped] = true }
          cli.on("--finish-handshake") { options[:finish_handshake] = true }
        end
        parser.parse!(arguments)
        raise AdmissionError, "invalid controller arguments" unless arguments.empty?

        options
      end

      def split_role(roles, value)
        role, separator, identity = value.partition("=")
        raise AdmissionError, "duplicate or invalid role argument" if separator.empty? || identity.empty? || roles.key?(role)

        [ role, identity ]
      end

      def add_role(roles, value)
        role, path = split_role(roles, value)
        roles[role] = path
      end

      def recovery_command(arguments, mode)
        args = arguments.dup
        index = args.index("--mode")
        args.slice!(index, 2) if index
        args.reject! { |arg| arg == "--finish-handshake" || arg.start_with?("--mode=") }
        Shellwords.join([ RbConfig.ruby, File.realpath(__FILE__), *args, "--mode", mode == "retire" ? "retire" : "recover" ])
      end

      def emit(message)
        @output.puts(JSON.generate(message))
        @output.flush
      end

      def read_command
        bytes = +"".b
        loop do
          raise AdmissionError, "controller caller exited; admission remains closed for recovery" if Process.ppid != @drain.parent_pid
          next unless IO.select([ @input ], nil, nil, 0.1)

          chunk = @input.read_nonblock(1025 - bytes.bytesize, exception: false)
          next if chunk == :wait_readable
          raise AdmissionError, "caller outcome unknown; admission remains closed" if chunk.nil?

          bytes << chunk
          raise AdmissionError, "invalid controller command; admission remains closed" if bytes.bytesize > 1024 || !bytes.ascii_only?
          return bytes if bytes.include?("\n")
        end
      end

      def handle_commands(revision)
        loop do
          command = read_command
          if command == "abort\n"
            @drain.abort
            return emit(status: "aborted")
          end
          value = JSON.parse(command)
          raise AdmissionError, "caller outcome unknown; admission remains closed" unless value.is_a?(Hash)

          case value["action"]
          when "checkpoint"
            @drain.checkpoint(value["phase"])
            emit(status: "checkpoint", phase: @drain.update_phase)
          when "resume"
            @drain.resume(revision, value["processes"], roles: value["roles"])
            return emit(status: "resumed")
          else
            raise AdmissionError, "caller outcome unknown; admission remains closed"
          end
        end
      end

      # Completion is durable and all locks are closed before this transport wait.
      def finish_handshake
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
        while Process.ppid == @drain.parent_pid && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          next unless IO.select([ @input ], nil, nil, 0.1)

          @input.read_nonblock(1025, exception: false)
          return
        end
      end

      def defer(error)
        begin
          @drain&.close
        rescue AdmissionError, SystemCallError, JSON::ParserError
          # The controller has already marked its requests for recovery.
        end
        preserve = !!(@drain && (@drain.acknowledged || @drain.preserve_requests))
        reason = error.is_a?(AdmissionError) ? error.message : error.class.name
        emit(status: "deferred", reason: reason, recovery_required: preserve, recovery_command: preserve ? @recovery : nil)
        1
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  %w[TERM INT].each do |signal|
    Signal.trap(signal) do
      Signal.trap("TERM", "IGNORE")
      Signal.trap("INT", "IGNORE")
      raise Paid::WorkerAdmission::AdmissionError, "controller interrupted; worker stop is not authorized"
    end
  end
  exit Paid::WorkerAdmission::Controller.run(ARGV)
end
