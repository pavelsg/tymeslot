defmodule Tymeslot.Provisioning.StagedFilesTest do
  use ExUnit.Case, async: true

  alias Tymeslot.Media.Uploads
  alias Tymeslot.Provisioning.StagedFiles
  alias Tymeslot.Provisioning.StagedFiles.Logo
  alias Tymeslot.Test.MediaFixtures

  @moduletag :security
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    run = Path.join(root, "run")
    File.mkdir!(run)
    File.chmod!(run, 0o700)
    manifest = Path.join(run, "manifest.json")
    File.write!(manifest, "{}")
    File.chmod!(manifest, 0o600)
    %{run: run, manifest: manifest}
  end

  test "accepts a private absolute manifest and bounds reads at 1 MiB", %{manifest: manifest} do
    assert {:ok, "{}"} = StagedFiles.read_manifest(manifest)
    maximum = :binary.copy("a", 1_048_576)
    File.write!(manifest, maximum)
    assert {:ok, ^maximum} = StagedFiles.read_manifest(manifest)
    File.write!(manifest, "!", [:append])
    assert {:error, :invalid_manifest} = StagedFiles.read_manifest(manifest)
  end

  test "requires a readable private run and manifest", %{manifest: manifest, run: run} do
    Enum.each([0o000, 0o644, 0o660], fn mode ->
      File.chmod!(manifest, mode)
      assert {:error, :invalid_manifest} = StagedFiles.read_manifest(manifest)
    end)

    File.chmod!(manifest, 0o600)
    File.chmod!(run, 0o755)
    assert {:error, :invalid_manifest} = StagedFiles.read_manifest(manifest)
  end

  test "dot components preserve the no-symlink check on the run directory", %{run: run} do
    bytes = MediaFixtures.read!("gps.png")
    File.write!(Path.join(run, "logo"), bytes)
    linked_run = run <> "-link"
    File.ln_s!(run, linked_run)

    assert {:ok, "{}"} = StagedFiles.read_manifest(run <> "/./manifest.json")
    assert {:ok, %Logo{}} = StagedFiles.read_logo(run <> "/./manifest.json", logo("logo", bytes))

    assert {:error, :invalid_manifest} =
             StagedFiles.read_manifest(linked_run <> "/./manifest.json")

    assert {:error, :invalid_logo} =
             StagedFiles.read_logo(linked_run <> "/./manifest.json", logo("logo", bytes))
  end

  test "refuses missing, invalid, nonregular and symlink manifest paths", %{
    manifest: manifest,
    run: run
  } do
    linked_run = run <> "-link"
    alias_path = manifest <> "-link"
    fifo = manifest <> "-fifo"
    File.ln_s!(run, linked_run)
    File.ln_s!(manifest, alias_path)
    assert {_output, 0} = System.cmd("mkfifo", [fifo], env: [])

    for path <- [
          nil,
          42,
          "",
          <<0>>,
          <<255>>,
          "manifest.json",
          run,
          alias_path,
          fifo,
          manifest <> "-missing",
          Path.join(linked_run, "manifest.json"),
          run <> "/../run/manifest.json"
        ] do
      assert {:error, :invalid_manifest} = StagedFiles.read_manifest(path)
    end
  end

  test "snapshots the exact source bytes and detects the format independently of the name",
       context do
    %{run: run, manifest: manifest} = context
    bytes = MediaFixtures.read!("gps.png")
    assets = Path.join(run, "assets")
    path = Path.join(assets, "brand.bin")
    File.mkdir!(assets)
    File.write!(path, bytes)
    digest = sha256(bytes)
    before_files = File.ls!(assets)

    assert {:ok, %Logo{bytes: ^bytes, extension: ".png", sha256: ^digest} = snapshot} =
             StagedFiles.read_logo(manifest, %{
               "file" => "./assets/brand.bin",
               "sha256" => String.upcase(digest)
             })

    assert File.ls!(assets) == before_files
    assert File.read!(path) == bytes
    File.write!(path, "subsequent replacement")
    assert snapshot.bytes == bytes
    refute inspect(snapshot, limit: :infinity) =~ "bytes:"
    refute inspect(snapshot, limit: :infinity) =~ digest
  end

  test "accepts each theme logo image format including animated WebP", %{
    run: run,
    manifest: manifest
  } do
    for {name, extension} <- [
          {"gps_portrait.jpg", ".jpg"},
          {"gps.png", ".png"},
          {"animated.webp", ".webp"}
        ] do
      bytes = MediaFixtures.read!(name)
      File.write!(Path.join(run, "logo"), bytes)

      assert {:ok, %Logo{bytes: ^bytes, extension: ^extension}} =
               StagedFiles.read_logo(manifest, logo("logo", bytes))
    end
  end

  test "requires the 32-byte hex digest of the exact original image", %{
    run: run,
    manifest: manifest
  } do
    bytes = MediaFixtures.read!("gps.png")
    File.write!(Path.join(run, "logo"), bytes)

    for digest <- [sha256("different"), String.duplicate("z", 64), "0", nil, false] do
      assert {:error, :invalid_logo} =
               StagedFiles.read_logo(manifest, %{"file" => "logo", "sha256" => digest})
    end
  end

  test "refuses traversal, absolute paths and symlinks at any position beneath the run", %{
    run: run,
    manifest: manifest
  } do
    sibling = run <> "-sibling"
    bytes = MediaFixtures.read!("gps_portrait.jpg")
    outside = Path.join(sibling, "logo")
    File.mkdir!(sibling)
    File.write!(outside, bytes)
    File.ln_s!(sibling, Path.join(run, "dir-link"))
    File.ln_s!(outside, Path.join(run, "file-link"))
    File.ln_s!(run, Path.join(run, "inside-link"))
    File.write!(Path.join(run, "logo"), bytes)

    for path <- [
          "",
          nil,
          ".",
          "..",
          "run-sibling",
          outside,
          "../run-sibling/logo",
          "inside-link/../logo",
          "dir-link/logo",
          "file-link",
          "inside-link/logo",
          "C:\\run-sibling\\logo",
          "\\\\server\\share",
          "C:/drive/logo",
          "logo/",
          "logo" <> <<0>>,
          <<255>>
        ] do
      assert {:error, :invalid_logo} = StagedFiles.read_logo(manifest, logo(path, bytes))
    end
  end

  test "refuses nonregular or writable-by-others asset paths before reading", %{
    run: run,
    manifest: manifest
  } do
    bytes = MediaFixtures.read!("gps.png")
    nested = Path.join(run, "assets")
    path = Path.join(nested, "logo")
    File.mkdir!(nested)
    File.write!(path, bytes)
    assert {_output, 0} = System.cmd("mkfifo", [Path.join(nested, "pipe")], env: [])
    assert {:error, :invalid_logo} = StagedFiles.read_logo(manifest, logo("assets", bytes))
    assert {:error, :invalid_logo} = StagedFiles.read_logo(manifest, logo("assets/pipe", bytes))
    File.chmod!(path, 0o666)
    assert {:error, :invalid_logo} = StagedFiles.read_logo(manifest, logo("assets/logo", bytes))
    File.chmod!(path, 0o644)
    File.chmod!(nested, 0o777)
    assert {:error, :invalid_logo} = StagedFiles.read_logo(manifest, logo("assets/logo", bytes))
  end

  test "rejects invalid image bytes, containers, formats and excessive dimensions", %{
    run: run,
    manifest: manifest
  } do
    png = MediaFixtures.read!("gps.png")
    # Keep the dimensions and trailer while truncating the compressed scanlines.
    {data, _length} = :binary.match(png, "IDAT")
    truncated_pixels = binary_part(png, 0, data + 8) <> binary_part(png, byte_size(png) - 12, 12)

    for bytes <- [
          "",
          "<svg/>",
          MediaFixtures.read!("animated.gif"),
          binary_part(png, 0, byte_size(png) - 4),
          truncated_pixels,
          MediaFixtures.png_declaring(8000, 5001)
        ] do
      File.write!(Path.join(run, "logo"), bytes)
      assert {:error, :invalid_logo} = StagedFiles.read_logo(manifest, logo("logo", bytes))
    end
  end

  test "refuses a source larger than the existing theme upload limit", %{
    run: run,
    manifest: manifest
  } do
    path = Path.join(run, "logo")

    # A real JPEG with a large sequence of valid APP15 metadata blocks.
    # Format, pixels and digest would all pass if the byte ceiling regressed.
    <<0xFFD8::16, rest::binary>> = MediaFixtures.read!("gps_portrait.jpg")
    segment = <<0xFFEF::16, 60_002::16, 0::size(480_000)>>
    copies = div(Uploads.max_file_size(:image), byte_size(segment)) + 1
    bytes = <<0xFFD8::16>> <> :binary.copy(segment, copies) <> rest
    File.write!(path, bytes)

    assert {:error, :invalid_logo} = StagedFiles.read_logo(manifest, logo("logo", bytes))
  end

  defp logo(path, bytes), do: %{"file" => path, "sha256" => sha256(bytes)}
  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
end
