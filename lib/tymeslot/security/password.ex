defmodule Tymeslot.Security.Password do
  @moduledoc """
  Password hashing and verification helpers, using Bcrypt.
  """

  # bcrypt base64 omits padding. The final character of the 16-byte salt
  # and of the 23-byte checksum each carries only the remaining high bits.
  @encoded_hash ~r/\A\$2[ab]\$(?:0[4-9]|[12][0-9]|3[01])\$[.\/A-Za-z0-9]{21}[.Oeu][.\/A-Za-z0-9]{30}[.CGKOSWaeimquy26]\z/

  @doc "Checks the canonical encoding accepted by the pinned bcrypt verifier without performing a hash."
  @spec valid_encoded_hash?(term()) :: boolean()
  def valid_encoded_hash?(hash) when is_binary(hash) and byte_size(hash) == 60,
    do: Regex.match?(@encoded_hash, hash)

  def valid_encoded_hash?(_hash), do: false

  @spec hash_password(String.t()) :: String.t()
  def hash_password(password) when is_binary(password) do
    Bcrypt.hash_pwd_salt(password)
  end

  @spec verify_password(String.t(), String.t()) :: boolean()
  def verify_password(password, hashed_password)
      when is_binary(password) and is_binary(hashed_password) do
    Bcrypt.verify_pass(password, hashed_password)
  end

  @doc """
  Simulates a password hash check to prevent timing attacks.

  Call this when a user lookup fails so that the response time is
  indistinguishable from a real password verification attempt.
  """
  @spec no_user_verify() :: false
  def no_user_verify do
    Bcrypt.no_user_verify()
  end
end
