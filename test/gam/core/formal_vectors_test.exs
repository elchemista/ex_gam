Code.require_file("../helper.exs", __DIR__)
Code.require_file("../support/formal_profile.ex", __DIR__)

defmodule ExGAM.Core.FormalVectorsTest do
  use ExUnit.Case, async: false

  alias ExGAM.Test.FormalProfile
  alias ExGAM.V04Test.{Fixture, Runtime}

  unless System.get_env("GAM_FORMAL_PATH"),
    do: @moduletag(skip: "set GAM_FORMAL_PATH to the GAM checkout")

  for trace <- ~w(valid/genesis valid/exact_budget valid/uncertain
                  adversarial/consent_replay adversarial/forged_authority invalid/out_of_order) do
    @tag :tmp_dir
    test "ExGAM agrees with #{trace}", %{tmp_dir: temp} do
      root = Path.expand(System.fetch_env!("GAM_FORMAL_PATH"))
      file = Path.join([root, "conformance", unquote(trace) <> ".json"])
      expand = Path.join([root, "conformance", "run.py"])
      runner = Path.join([root, "lean", ".lake/build/bin/gam-run"])
      {expanded, 0} = System.cmd("python3", [expand, "--expand", file])
      input = JSON.decode!(expanded)
      state = FormalProfile.start(input["genesis"])
      on_exit(fn -> Fixture.stop_domain(state.fixture) end)

      check_prefix(runner, temp, input, 0, state)

      final =
        input["commands"]
        |> Enum.with_index(1)
        |> Enum.reduce(state, fn {command, index}, previous ->
          next = FormalProfile.step(previous, command)
          check_prefix(runner, temp, input, index, next)
          next
        end)

      assert FormalProfile.summary(final) == JSON.decode!(File.read!(file))["expect"]
      f = final.fixture
      assert {:ok, _} = ExGAM.Audit.verify(Fixture.snapshot(f), f.constitution, Runtime.now())
    end
  end

  defp check_prefix(runner, temp, input, count, state) do
    if File.regular?(runner) do
      path = Path.join(temp, "prefix.json")
      File.write!(path, JSON.encode!(Map.update!(input, "commands", &Enum.take(&1, count))))
      {result, 0} = System.cmd(runner, [path])
      assert FormalProfile.summary(state) == JSON.decode!(result)
    end
  end
end
