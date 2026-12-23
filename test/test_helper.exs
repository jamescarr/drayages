alias Drayages.TestRepo

_ = TestRepo.__adapter__().storage_up(TestRepo.config())
{:ok, _} = TestRepo.start_link()
_ = Ecto.Migrator.up(TestRepo, 1, Drayages.TestRepo.AddOban, log: false)

{:ok, _} =
  Supervisor.start_link(
    [
      {Phoenix.PubSub, name: Drayages.TestPubSub},
      {Oban, repo: Drayages.TestRepo, testing: :manual}
    ],
    strategy: :one_for_one
  )

Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)
ExUnit.start()
