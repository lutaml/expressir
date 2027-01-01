# frozen_string_literal: true

module Expressir
  module Oracle
    # Pinned reference-oracle versions and release assets.
    #
    # The committed goldens under spec/fixtures/oracle were captured
    # with these versions. The live CI workflow, the `rake oracle:fetch*`
    # tasks and the parity report all read these constants, so a version
    # refresh happens in one place. Digests are the SHA-256 values
    # published on the GitHub release assets.
    module Pins
      EENGINE_VERSION = "5.1.0"
      EENGINE_TAG = "eeng-#{EENGINE_VERSION}".freeze
      EENGINE_RELEASE_SOURCE =
        "https://github.com/expresslang/eengine-releases"

      EENGINE_ASSETS = {
        %w[darwin arm64] => {
          asset: "eengine-#{EENGINE_VERSION}-mac-arm64-sbcl",
          sha256: "966f70fc25c79de513e71672d34150b55b3006478dca0bd0f54093fa3096e699",
        }.freeze,
        %w[darwin x86_64] => {
          asset: "eengine-#{EENGINE_VERSION}-mac-x86-64-sbcl",
          sha256: "dadbb06ee01121005e64e41177def16cf9c8393e5dc32a5fc54d95cda63f8ae9",
        }.freeze,
        %w[linux x86_64] => {
          asset: "eengine-#{EENGINE_VERSION}-lnx-x86-64-sbcl",
          sha256: "73b2536e1031d26dd40b31c3dd61280a559948f37bdb0f19d297bae2fa82741d",
        }.freeze,
        %w[linux arm64] => {
          asset: "eengine-#{EENGINE_VERSION}-lnx-arm64-sbcl",
          sha256: "a5435a40cbfcfbd0cd4aa346005934c4b941aa740e7c39f6f4efa0d43c0b14df",
        }.freeze,
        %w[linux aarch64] => {
          asset: "eengine-#{EENGINE_VERSION}-lnx-arm64-sbcl",
          sha256: "a5435a40cbfcfbd0cd4aa346005934c4b941aa740e7c39f6f4efa0d43c0b14df",
        }.freeze,
        %w[mingw x86_64] => {
          asset: "eengine-#{EENGINE_VERSION}-win-x86-64-sbcl.exe",
          sha256: "354a64b70fa23ba96dfe09863e3c47d333014dfec01a270e05cf9b32812ac526",
        }.freeze,
      }.freeze

      EEP_VERSION = "V1.4.45"
      EEP_TAG = "v1.4.45"
      EEP_RELEASE_SOURCE = "https://github.com/expresslang/eep-releases"

      # EEP is binary-only. The macOS assets are x86-64; on Apple
      # Silicon the fetched binary runs through Rosetta behind a small
      # wrapper (the `wrapper` key names the arch command prefix).
      EEP_ASSETS = {
        %w[darwin arm64] => {
          asset: "eep-macos-12-x64",
          sha256: "8c9fb9363286a4d66867c97353745572193f4aa408b88551a2e46f67fb2cb8f0",
          wrapper: "arch -x86_64",
        }.freeze,
        %w[darwin x86_64] => {
          asset: "eep-macos-12-x64",
          sha256: "8c9fb9363286a4d66867c97353745572193f4aa408b88551a2e46f67fb2cb8f0",
        }.freeze,
        %w[linux x86_64] => {
          asset: "eep-linux-x64",
          sha256: "055766308589585932171414721b5151f9c66638ddf52758fc6950098d6ca3b6",
        }.freeze,
        %w[mingw x86_64] => {
          asset: "eep-windows-x86.exe",
          sha256: "a98d942bc5bac896e808d284b45f7072588e5d3029eeb24b337503709cadf51d",
        }.freeze,
      }.freeze
    end
  end
end
