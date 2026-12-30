# frozen_string_literal: true

require "docker-api"
require "uri"

module Containers
  module Backends
    class RemoteDocker < Base
      DEFAULT_PORT = 2376
      REQUIRED_TLS_OPTIONS = {
        client_cert: "REMOTE_DOCKER_CERT",
        client_key: "REMOTE_DOCKER_KEY",
        ssl_ca_file: "REMOTE_DOCKER_CA"
      }.freeze

      attr_reader :connection, :docker_url, :identifier, :proxy_external_url

      def self.from_env(env = ENV)
        host = env["REMOTE_DOCKER_HOST"].presence
        return unless host

        new(
          host: host,
          identifier: env["REMOTE_DOCKER_IDENTIFIER"].presence,
          tls_config: REQUIRED_TLS_OPTIONS.to_h { |key, env_key| [ key, env[env_key].presence ] }
        )
      end

      def initialize(host:, identifier: nil, tls_config:, proxy_external_url: nil)
        @docker_url = normalize_url(host)
        @identifier = identifier.presence || derive_identifier(@docker_url)
        @proxy_external_url = proxy_external_url.presence
        @tls_config = build_tls_config(tls_config)
        validate_tls_config!
        @connection = Docker::Connection.new(@docker_url, @tls_config)
      end

      def remote?
        true
      end

      def supports_host_paths?
        false
      end

      def owns_host?(host)
        host.present? && host.to_s == remote_host
      end

      def ping
        Docker.ping(connection)
      end

      def system_info
        Docker.info(connection)
      end

      def get_container(id, deadline: nil)
        Docker::Container.get(id, {}, connection_with_deadline(connection, deadline))
      end

      def create_container(config = nil, deadline: nil, **keyword_config)
        config ||= keyword_config
        return Docker::Container.create(config, connection) unless deadline

        Docker::Container.create(config, connection_with_deadline(connection, deadline))
      end

      def start_container(container, deadline: nil)
        with_deadline(container, deadline) { container.start }
      end

      # @spec CONTAINER-RUNTIME-082
      def stop_container(container, deadline: nil, **options)
        with_deadline(container, deadline) { container.stop(options.stringify_keys) }
      end

      def delete_container(container, deadline: nil, **options)
        with_deadline(container, deadline) { container.delete(**options) }
      end

      def exec_in_container(container, command, deadline: nil, **options, &block)
        with_deadline(container, deadline) { container.exec(command, **options, &block) }
      end

      def exec_in_container_with_stdin(container, command, stdin:, wait:, deadline: nil, recoverable: false, **options, &block)
        if recoverable
          return RemoteAgentExec.call(backend: self, container:, command:, stdin:, wait:, deadline:, **options, &block)
        end

        deadline_options = deadline ? { deadline: deadline } : {}
        DockerExecWithStdin.call(container:, command:, stdin:, wait:, **deadline_options, **options, &block)
      end

      def container_stats(container, **options)
        container.stats(**options)
      end

      def container_logs(container, **options)
        container.streaming_logs(**options)
      end

      def list_containers(**options)
        Docker::Container.all(options, connection)
      end

      def get_network(name, deadline: nil)
        Docker::Network.get(name, {}, connection_with_deadline(connection, deadline))
      end

      def create_network(name, config = nil, deadline: nil, **keyword_config)
        config ||= keyword_config
        Docker::Network.create(name, config, connection_with_deadline(connection, deadline))
      end

      def pull_image(config)
        Docker::Image.create(config, nil, connection)
      end

      def get_image(name)
        Docker::Image.get(name, {}, connection)
      end

      def build_image(dockerfile, opts = {}, &block)
        Docker::Image.build(dockerfile, opts, connection, &block)
      end

      def list_images(opts = {})
        Docker::Image.all(opts, connection)
      end

      def delete_image(name, **opts)
        Docker::Image.remove(name, opts, connection)
      end

      def list_volumes
        Docker::Volume.all({}, connection)
      end

      def create_volume(name, options = nil, host: nil, **keyword_options)
        Docker::Volume.create(name, normalize_volume_options(options, keyword_options), connection)
      end

      def get_volume(name, host: nil)
        Docker::Volume.get(name, connection)
      end

      # @spec CONTAINER-RUNTIME-091
      def delete_volume(volume, **options)
        volume.remove(options, connection)
      end

      private

      def with_deadline(container, deadline)
        return yield unless deadline

        original_connection = container.connection
        container.connection = connection_with_deadline(original_connection, deadline)
        yield
      ensure
        container.connection = original_connection if original_connection
      end

      # @spec CONTAINER-RUNTIME-082
      def connection_with_deadline(selected_connection, deadline)
        return selected_connection unless deadline

        Docker::Connection.new(selected_connection.url, selected_connection.options.merge(
          timeout: deadline, connect_timeout: deadline, read_timeout: deadline,
          write_timeout: deadline, retry_limit: 0
        ))
      end

      def build_tls_config(tls_config)
        tls_config.to_h.compact.merge(scheme: "https")
      end

      def normalize_volume_options(options, keyword_options)
        (options || {}).merge(keyword_options.transform_keys(&:to_s))
      end

      def validate_tls_config!
        missing = REQUIRED_TLS_OPTIONS.keys.reject { |key| @tls_config[key].present? }
        return if missing.empty?

        missing_env_keys = missing.map { |key| REQUIRED_TLS_OPTIONS.fetch(key) }
        raise ArgumentError, "Remote Docker TLS config requires #{missing_env_keys.join(', ')}"
      end

      def normalize_url(host)
        url = host.to_s
        url = "tcp://#{url}" unless url.include?("://")

        uri = URI.parse(url)
        return url if uri.port

        "#{url}:#{DEFAULT_PORT}"
      rescue URI::InvalidURIError => e
        raise ArgumentError, "Invalid remote Docker host #{host.inspect}: #{e.message}"
      end

      def derive_identifier(url)
        URI.parse(url).host
      rescue URI::InvalidURIError
        nil
      end

      def remote_host
        @remote_host ||= URI.parse(@docker_url).host
      rescue URI::InvalidURIError
        nil
      end
    end
  end
end
