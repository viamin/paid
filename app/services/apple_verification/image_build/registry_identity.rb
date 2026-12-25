# frozen_string_literal: true

require "net/http"
require "uri"

module AppleVerification
  module ImageBuild
    # Resolves the identity of a published artifact in an OCI-compatible
    # registry. The registry digest identifies the pushed artifact; it is a
    # different scheme from the digest the operator setup preflight computes
    # over the local Tart VM directory, so the two are never compared.
    # @spec APPLE-IMAGE-007
    class RegistryIdentity
      Identity = Data.define(:reference, :tag, :digest)
      Response = Data.define(:status, :headers, :body)
      MANIFEST_ACCEPT = [
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json"
      ].join(", ")
      DIGEST_HEADER = "docker-content-digest"

      RegistryError = Class.new(StandardError)

      class << self
        def call(reference:, tag:, token: nil, transport: nil)
          new(reference: reference, tag: tag, token: token, transport: transport).call
        end
      end

      def initialize(reference:, tag:, token: nil, transport: nil)
        @reference = reference.to_s
        @tag = tag.to_s
        @token = token
        @transport = transport || HttpTransport.new
      end

      def call
        digest = manifest_digest
        return Identity.new(reference: reference, tag: tag, digest: digest) if digest.to_s.match?(/\Asha256:[0-9a-f]{64}\z/)

        raise RegistryError, "the registry did not return an immutable sha256 digest for #{reference}:#{tag}"
      end

      def host
        reference.split("/").first.to_s
      end

      def repository
        reference.split("/", 2).last.to_s
      end

      private

      attr_reader :reference, :tag, :token, :transport

      def manifest_digest
        response = transport.get(uri: manifest_uri, headers: manifest_headers)
        return nil unless response.status.between?(200, 299)

        response.headers[DIGEST_HEADER]
      end

      def manifest_uri
        URI.parse("https://#{host}/v2/#{repository}/manifests/#{tag}")
      end

      def manifest_headers
        headers = { "Accept" => MANIFEST_ACCEPT }
        bearer = registry_token
        headers["Authorization"] = "Bearer #{bearer}" if bearer.present?
        headers
      end

      # Registries that require a pull token hand one out at their token
      # endpoint. A registry that does not answer leaves the request
      # unauthenticated unless the operator supplied a token.
      def registry_token
        return token if token.present?

        response = transport.get(uri: token_uri, headers: {})
        return nil unless response.status.between?(200, 299)

        JSON.parse(response.body)["token"]
      rescue JSON::ParserError
        nil
      end

      def token_uri
        URI.parse("https://#{host}/token?scope=repository:#{repository}:pull&service=#{host}")
      end

      class HttpTransport
        OPEN_TIMEOUT = 5
        READ_TIMEOUT = 30

        def get(uri:, headers:)
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = uri.scheme == "https"
          http.open_timeout = OPEN_TIMEOUT
          http.read_timeout = READ_TIMEOUT

          response = http.start { |client| client.request(Net::HTTP::Get.new(uri, headers)) }
          Response.new(status: response.code.to_i, headers: response.each_header.to_h, body: response.body)
        rescue StandardError => error
          raise RegistryError, "the registry could not be reached: #{error.message}"
        end
      end
    end
  end
end
