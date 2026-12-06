package com.game_manager.gm.idempotency;

import static org.assertj.core.api.Assertions.assertThat;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.ObjectMapper;

class CanonicalRequestHasherTest {
    private final ObjectMapper mapper = new ObjectMapper();
    private final CanonicalRequestHasher hasher = new CanonicalRequestHasher(mapper);

    @Test
    void ignoresObjectOrderWhitespaceAndEquivalentNumberFormatting() throws Exception {
        var first = mapper.readTree("{\"items\":[{\"quantity\":1,\"productId\":\"a\"}],\"value\":1.0}");
        var second = mapper.readTree(" { \"value\" : 1.00, \"items\" : [ { \"productId\" : \"a\", \"quantity\" : 1 } ] } ");
        assertThat(hasher.hash(first)).isEqualTo(hasher.hash(second));
    }

    @Test
    void preservesArrayOrderAndSemanticDifferences() throws Exception {
        assertThat(hasher.hash(mapper.readTree("{\"items\":[1,2]}")))
                .isNotEqualTo(hasher.hash(mapper.readTree("{\"items\":[2,1]}")));
    }
}
