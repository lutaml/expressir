# frozen_string_literal: true

module ExpressgTestRenderer
  # Deterministic stand-in for the etassia renderer: emits one anchor
  # per DIM node link so the EXPRESS-G hotspot contract can be tested
  # without a native engine.
  class HrefRenderer
    def initialize(pattern: nil)
      @pattern = pattern
    end

    def render(document)
      hrefs = document["graph"]["children"]
        .filter_map { |node| node.dig("link", "href") }
      hrefs = @pattern.call(hrefs) if @pattern
      anchors = hrefs.map { |href| %(<a href="#{href}"></a>) }.join
      %(<svg xmlns="http://www.w3.org/2000/svg">#{anchors}</svg>)
    end
  end
end
