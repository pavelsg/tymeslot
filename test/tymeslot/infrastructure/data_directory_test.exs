defmodule Tymeslot.Infrastructure.DataDirectoryTest do
  use ExUnit.Case, async: true

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_system_env: 1]

  alias Tymeslot.Infrastructure.DataDirectory

  @moduletag :infrastructure

  test "defaults to the original container location" do
    for value <- [nil, ""] do
      with_scoped_system_env(%{"TYMESLOT_DATA_DIR" => value})

      assert DataDirectory.path!() == "/app/data"
    end
  end

  test "preserves absolute paths, including spaces" do
    with_scoped_system_env(%{"TYMESLOT_DATA_DIR" => "/var/lib/tenant state"})

    assert DataDirectory.path!() == "/var/lib/tenant state"
  end

  test "refuses a path that would depend on the caller's working directory" do
    with_scoped_system_env(%{"TYMESLOT_DATA_DIR" => "state"})

    assert_raise ArgumentError, "TYMESLOT_DATA_DIR must be an absolute path", fn ->
      DataDirectory.path!()
    end
  end
end
