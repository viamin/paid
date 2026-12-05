# frozen_string_literal: true

RSpec.configure do |config|
  config.before(:suite) do
    group = RSpec.world.example_groups.find { |candidate| candidate.metadata[:described_class] == RetryWithProcessGroup }
    raise "Supervisor fixture group missing" unless group

    group.new.send(:with_native_tool_download_stub, failures: 1, lingering_child: true) do |environment, installer, attempts, ready, child_file|
      child = nil
      birth = nil
      read_identity = lambda do
        File.read("/proc/#{child}/stat").split
      rescue Errno::ENOENT
        nil
      end
      begin
        first = Process.spawn(environment, installer, out: File::NULL, err: File::NULL)
        first_status = Process.wait2(first).last.exitstatus
        child = Integer(File.read(child_file))
        identity = File.read("/proc/#{child}/stat").split
        birth = identity.fetch(21)
        raise "Negative control child was not live" if identity.fetch(2) == "Z"

        second = Process.spawn(environment, installer, out: File::NULL, err: File::NULL)
        second_status = Process.wait2(second).last.exitstatus
        raise "Bad retry order was not rejected" unless first_status == 22 && second_status == 42
        raise "Attempt two was recorded before cleanup" unless File.readlines(attempts, chomp: true) == [ "1" ]
        raise "Bad retry reached success" if File.exist?(ready)
      ensure
        current = read_identity.call if child
        if birth && current && current.fetch(21) == birth
          begin
            Process.kill("TERM", child) unless current.fetch(2) == "Z"
          rescue Errno::ESRCH
            nil
          end
          100.times do
            current = read_identity.call
            break unless current && current.fetch(21) == birth && current.fetch(2) != "Z"

            sleep 0.01
          end
          current = read_identity.call
          raise "Negative control child remains live" if current && current.fetch(21) == birth && current.fetch(2) != "Z"
        end
      end
      FileUtils.mkdir_p("tmp/test_prof")
      File.write("tmp/test_prof/native-ordering-control.json", JSON.generate(
        first_exit: first_status, before_retry_exit: second_status, bad_order_rejected: true, child_cleanup_completed: true
      ))
    end
  end
end
