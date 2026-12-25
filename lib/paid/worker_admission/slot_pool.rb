# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"

module Paid
  module WorkerAdmission
    # Slot inode identities are durable: unlinking a held lease must not mint
    # another budget for a replacement generation.
    # @spec TEMPORAL-ORCHESTRATION-027
    class SlotPool
      class IdentityError < ArgumentError; end

      attr_reader :directory, :capacity, :identity

      def initialize(directory:, name:, capacity:)
        raise ArgumentError, "invalid slot pool name" unless name.match?(/\A[a-z]+-(workflow|activity|local)(-(sticky|nonsticky)-poll|-poll)?\z/)

        @capacity = Integer(capacity)
        raise ArgumentError, "invalid slot capacity" unless @capacity.between?(1, 10_000)

        FileUtils.mkdir_p(directory, mode: 0o700)
        @directory = File.realpath(directory)
        info = File.stat(@directory)
        raise ArgumentError, "unsafe slot pool directory" unless info.uid == Process.uid && (info.mode & 0o022).zero?

        @directory_identity = inode(info)
        @name = name
        @configuration = File.join(@directory, "#{name}.capacity")
        configure!
      end

      def acquire
        unless inode(File.stat(directory)) == @directory_identity && inode(File.lstat(@configuration)) == identity.values_at("device", "inode")
          raise IdentityError, "shared slot pool identity changed"
        end

        capacity.times do |index|
          lease = open_owned_file(lease_path(index))
          unless inode(lease.stat) == @leases.fetch(index)
            lease.close
            raise IdentityError, "shared slot lease identity changed"
          end
          return lease if lease.flock(File::LOCK_EX | File::LOCK_NB)

          lease.close
        end
        nil
      end

      private

      def inode(info)
        [ info.dev, info.ino ]
      end

      def lease_path(index)
        File.join(directory, "#{@name}-#{index}.lock")
      end

      def configure!
        open_owned_file(@configuration, create: true) do |file|
          file.flock(File::LOCK_EX)
          stored = file.read(1_048_577).to_s
          raise ArgumentError, "invalid slot pool configuration" if stored.bytesize > 1_048_576

          if stored.empty?
            @leases = capacity.times.map do |index|
              open_owned_file(lease_path(index), create: true) { |lease| inode(lease.stat) }
            end
            configuration = { "id" => SecureRandom.uuid, "capacity" => capacity, "leases" => @leases }
            file.write(JSON.generate(configuration))
            file.flush
            file.fsync
          else
            configuration = JSON.parse(stored)
            unless configuration.is_a?(Hash) && configuration["capacity"] == capacity
              raise ArgumentError, "shared slot capacity differs; drain all generations before reconfiguration"
            end
            @leases = configuration.fetch("leases")
          end
          unless @leases.is_a?(Array) && @leases.length == capacity && @leases.uniq.length == capacity &&
              configuration["id"].to_s.match?(/\A[0-9a-f-]{36}\z/)
            raise ArgumentError, "invalid slot pool identity"
          end
          @leases.each_with_index do |expected, index|
            open_owned_file(lease_path(index)) do |lease|
              raise IdentityError, "shared slot lease identity changed" unless inode(lease.stat) == expected
            end
          end
          @identity = { "id" => configuration.fetch("id"), "device" => file.stat.dev, "inode" => file.stat.ino }.freeze
        end
      end

      def open_owned_file(path, create: false)
        flags = File::RDWR | File::NOFOLLOW | File::NONBLOCK
        flags |= File::CREAT if create
        file = File.open(path, flags, 0o600)
        info = file.stat
        unless info.file? && info.uid == Process.uid && (info.mode & 0o077).zero?
          file.close
          raise ArgumentError, "unsafe slot pool file"
        end
        return file unless block_given?

        begin
          yield file
        ensure
          file.close
        end
      end
    end
  end
end
