defmodule Tymeslot.Security.PasswordTest do
  use ExUnit.Case, async: true

  alias Tymeslot.Security.Password

  @moduletag :security

  test "accepts the two canonical bcrypt encodings understood by the native verifier" do
    hash = Password.hash_password("fixture password")
    <<_prefix::binary-size(4), body::binary>> = hash

    for prefix <- ["$2a$", "$2b$"] do
      assert Password.valid_encoded_hash?(prefix <> body)
      assert Password.verify_password("fixture password", prefix <> body)
    end
  end

  test "checks supported cost, alphabet, canonical padding and exact length before accepting an imported hash" do
    salt = String.duplicate("a", 21)
    digest = String.duplicate("z", 30)
    payload = salt <> "u" <> digest <> "6"

    for cost <- ["04", "10", "31"],
        do: assert(Password.valid_encoded_hash?("$2b$" <> cost <> "$" <> payload))

    for hash <- [
          nil,
          1,
          "",
          "$2b$04$" <> payload <> ".",
          "$2y$04$" <> payload,
          "$2b$03$" <> payload,
          "$2b$32$" <> payload,
          "$2b$4$" <> payload,
          "$2b$04$" <> salt <> "v" <> digest <> "6",
          "$2b$04$" <> salt <> "u" <> digest <> "7",
          "$2b$04$" <> String.replace(payload, "z", "+")
        ] do
      refute Password.valid_encoded_hash?(hash)
    end
  end
end
