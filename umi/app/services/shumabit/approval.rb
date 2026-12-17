# frozen_string_literal: true

# The approval a signed-in staff member types to run numbered actions. This is the only place that reads approval
# text, and it reads it exactly as the bridge does:
#
# 1. any CR, LF, U+2028 or U+2029 refuses the text;
# 2. only leading and trailing spaces and tabs are removed (String#strip would also remove NUL and others);
# 3. the whole rest must be the option numbers alone, for example `1`, `1+2` or `2,1`.
#
# A bare number names no draft itself: it counts only through the target bound when the note was created
# (Umi::Shumabit::TargetBinding).
module Umi::Shumabit::Approval
  LINE_BREAK = /[\r\n\u2028\u2029]/
  EDGE_SPACE = /\A[ \t]+|[ \t]+\z/
  GRAMMAR = /\A[1-6](?:[+,][1-6]){0,5}\z/

  Parsed = Data.define(:options)

  module_function

  # The option numbers in typed order, or nil when the text is not an approval.
  def parse(content)
    return unless content.is_a?(String) && !content.match?(LINE_BREAK)

    text = content.gsub(EDGE_SPACE, '')
    Parsed.new(options: text.split(/[+,]/).map(&:to_i)) if GRAMMAR.match?(text)
  end
end
