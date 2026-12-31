import Config

config :caudata, :env, Mix.env()

config :logger, level: :info

if Mix.env() == :test do
  System.put_env("CAUDATA_SSH_CONFIG_PATH", "test/fixtures/mock_ssh_config")
  config :caudata, :log_debounce_delay, 0
  config :caudata, :stats_debounce_delay, 0
  config :caudata, :event_refresh_debounce_delay, 0
end
