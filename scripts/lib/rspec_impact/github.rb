# frozen_string_literal: true

require "net/http"
require "uri"

module Paid
  module RspecImpact
    class Github
      def initialize(repo:, token:)
        RspecImpact.check(repo.match?(%r{\A[\w.-]+/[\w.-]+\z}) && !token.to_s.empty?, "github_unavailable")
        @repo, @token = repo, token
      end

      attr_reader :repo

      def repository = get("")
      def head(branch) = get("commits/#{URI.encode_www_form_component(branch)}").fetch("sha")
      def pull_request(number) = get("pulls/#{Integer(number)}")
      def runs(sha) = pages("actions/runs", "workflow_runs", "head_sha" => sha, "event" => "push")
      # The provider's conclusion filter can omit freshly completed successful
      # runs, so select completed successes from the unfiltered event listing.
      def publishers
        pages("actions/workflows/test-impact-baseline.yml/runs", "workflow_runs", "event" => "workflow_run")
          .select { |run| run["status"] == "completed" && run["conclusion"] == "success" }
      end
      def artifacts(run_id) = pages("actions/runs/#{Integer(run_id)}/artifacts", "artifacts")
      # @spec TEST-SUITE-054
      def baseline_artifacts = pages("actions/artifacts", "artifacts", "name" => "rspec-impact-baseline")
      def jobs(run) = pages("actions/runs/#{Integer(run.fetch('id'))}/attempts/#{Integer(run.fetch('run_attempt'))}/jobs", "jobs")

      def get(path, query = {})
        url = URI("https://api.github.com/repos/#{@repo}#{path.empty? ? '' : '/' + path}")
        url.query = URI.encode_www_form(query) unless query.empty?
        JSON.parse(request(url, limit: 8 * 1024 * 1024))
      end

      def pages(path, key, query = {})
        result = []
        10.times do |index|
          data = get(path, query.merge("per_page" => 100, "page" => index + 1))
          items = data.fetch(key)
          RspecImpact.check(items.is_a?(Array), "github_unavailable")
          result.concat(items)
          return result if result.size >= data.fetch("total_count")
          RspecImpact.check(!items.empty?, "github_incomplete")
        end
        raise Unavailable, "github_incomplete"
      end

      # @spec TEST-SUITE-033 TEST-SUITE-054
      def download(artifact, path, max_bytes: LIMIT)
        RspecImpact.check(!artifact.fetch("expired") && artifact.fetch("size_in_bytes").between?(1, LIMIT), "artifact_unavailable")
        RspecImpact.check(max_bytes.is_a?(Integer) && max_bytes.between?(1, LIMIT) &&
          artifact.fetch("size_in_bytes") <= max_bytes, "artifact_too_large")
        uri = URI("https://api.github.com/repos/#{@repo}/actions/artifacts/#{Integer(artifact.fetch('id'))}/zip")
        File.binwrite(path, request(uri, limit: max_bytes))
      end

      private

      def request(uri, limit:, redirects: 0)
        RspecImpact.check(uri.scheme == "https" && !uri.userinfo && redirects <= 5, "github_unavailable")
        headers = { "User-Agent" => "Paid-shadow-test-impact", "Accept" => "application/vnd.github+json" }
        headers["Authorization"] = "Bearer #{@token}" if uri.host == "api.github.com"
        content = String.new(encoding: Encoding::BINARY)
        Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 20, write_timeout: 20) do |http|
          http.request(Net::HTTP::Get.new(uri, headers)) do |response|
            if response.is_a?(Net::HTTPRedirection)
              return request(URI.join(uri, response.fetch("location")), limit: limit, redirects: redirects + 1)
            end
            RspecImpact.check(response.is_a?(Net::HTTPSuccess), "github_unavailable")
            response.read_body do |chunk|
              RspecImpact.check(content.bytesize + chunk.bytesize <= limit, "artifact_too_large")
              content << chunk
            end
          end
        end
        content
      rescue JSON::ParserError, KeyError, TypeError, ArgumentError, SocketError, IOError, SystemCallError, Timeout::Error
        raise Unavailable, "github_unavailable"
      end
    end
  end
end
