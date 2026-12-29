# frozen_string_literal: true

require_relative "test_helper"
require "digest"

# Verifies every vendored frontend file in public/vendor/ is listed in
# public/vendor/VERSIONS.md with the correct SHA-256 hash (issue #50).
# Runs in CI via `bundle exec rake test` (test/**/test_*.rb pattern).
class TestVendorIntegrity < Minitest::Test
  VENDOR_DIR = File.expand_path("../public/vendor", __dir__)
  VERSIONS_PATH = File.join(VENDOR_DIR, "VERSIONS.md")

  # Parses the "## Integrity (SHA-256)" section of VERSIONS.md.
  # Format per entry: - `filename`: `<64-hex-sha256>`
  def recorded_hashes
    content = File.read(VERSIONS_PATH)
    section = content[/^## Integrity \(SHA-256\)(.*?)(?=^## |\z)/m] or
      flunk("Expected VERSIONS.md to contain an '## Integrity (SHA-256)' section")

    hashes = {}
    section.scan(/-\s+`([^`]+)`: `([0-9a-f]{64})`/) do |filename, hexdigest|
      hashes[filename] = hexdigest
    end
    hashes
  end

  def vendored_files
    Dir.children(VENDOR_DIR)
       .reject { |name| name == "VERSIONS.md" }
       .select { |name| File.file?(File.join(VENDOR_DIR, name)) }
       .sort
  end

  def sha256_of(path)
    digest = Digest::SHA256.new
    File.open(path, "rb") do |io|
      while (chunk = io.read(64 * 1024))
        digest.update(chunk)
      end
    end
    digest.hexdigest
  end

  def test_every_vendored_file_is_listed_in_versions
    refute_empty vendored_files, "Expected vendored files under public/vendor/"

    hashes = recorded_hashes
    vendored_files.each do |filename|
      assert hashes.key?(filename),
             "Expected #{filename} to be listed in VERSIONS.md Integrity section; " \
             "add it with: sha256sum public/vendor/#{filename}"
    end
  end

  def test_recorded_hashes_match_files_on_disk
    hashes = recorded_hashes
    refute_empty hashes, "Expected at least one SHA-256 entry in VERSIONS.md Integrity section"

    hashes.each do |filename, expected|
      path = File.join(VENDOR_DIR, filename)
      assert File.file?(path), "Expected vendored file listed in VERSIONS.md to exist on disk: #{path}"
      assert_equal expected, sha256_of(path),
                   "SHA-256 mismatch for #{filename}: VERSIONS.md records #{expected} " \
                   "but the file on disk hashes to #{sha256_of(path)}. " \
                   "If this vendored file was updated deliberately, update VERSIONS.md in the same change; " \
                   "otherwise investigate possible tampering/drift."
    end
  end

  def test_versions_lists_no_stale_entries
    hashes = recorded_hashes
    on_disk = vendored_files
    hashes.each_key do |filename|
      assert_includes on_disk, filename,
                      "VERSIONS.md lists #{filename} but it is not present in public/vendor/"
    end
    assert_equal on_disk.sort, hashes.keys.sort,
                 "VERSIONS.md Integrity entries must exactly match the vendored files on disk"
  end
end
