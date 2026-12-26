# frozen_string_literal: true

require "English"
require "shellwords"

module SmokeRSpec
  def self.run(env, arguments)
    command = [ "bundle", "exec", "rspec", *arguments ]
    puts "Running #{Shellwords.join(command)}"
    yield if block_given?

    return 0 if system(env.merge("COVERAGE" => "false"), *command)

    $CHILD_STATUS&.exitstatus || 1
  end
end
