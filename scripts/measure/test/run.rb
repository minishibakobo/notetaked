# frozen_string_literal: true

# 全件を1つのプロセスで流す。個別の実行は`ruby scripts/measure/test/cut_test.rb`でもよい。
Dir[File.join(__dir__, "*_test.rb")].sort.each { |f| require f }
