import Config

if config_env() == :test do
  config :drayages, Drayages.TestRepo,
    username: System.get_env("PGUSER", "postgres"),
    password: System.get_env("PGPASSWORD", "postgres"),
    hostname: System.get_env("PGHOST", "localhost"),
    port: String.to_integer(System.get_env("PGPORT", "5432")),
    database: "drayages_test",
    pool: Ecto.Adapters.SQL.Sandbox

  config :drayages, store: Drayages.MemoryStore, pubsub: Drayages.TestPubSub
  config :logger, level: :warning
end
