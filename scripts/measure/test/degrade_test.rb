# frozen_string_literal: true

require "minitest/autorun"
require "open3"

class DegradeTest < Minitest::Test
  DEGRADE_SWIFT = File.expand_path("../degrade.swift", __dir__)

  # 残響の減衰・SNR・クリップなどの純計算は、script自身の`--self-test`が確かめる。ここでは全件が通ることを見る。
  def test_degrade_swiftのself_testが全件通る
    out, status = Open3.capture2e("swift", DEGRADE_SWIFT, "--self-test")
    assert status.success?, out
    assert_includes out, "self-test: 全件ok"
    refute_match(/^FAIL/, out)
  end
end
