package io.duo.sim.control.metrics;

import io.duo.sim.kernel.api.Event;
import org.junit.jupiter.api.Test;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicLong;

import static org.junit.jupiter.api.Assertions.assertEquals;

/** MetricsCollector 跨场景世代游标（2026-12-20）：事件流更换后不得把新流前 cursor 条当作已消费。 */
class MetricsCollectorEpochTest {

    private static Event injected() {
        return Event.sim("sim.fault-injected", "workers", Map.of("action", "crash"));
    }

    @Test
    void newEngineEpochRecountsFromStartEvenWhenNewStreamIsNotShorter() {
        AtomicLong epoch = new AtomicLong(1);
        List<Event> stream = new ArrayList<>();
        for (int i = 0; i < 10; i++) {
            stream.add(injected());
        }
        MetricsCollector m = new MetricsCollector(epoch::get, () -> List.copyOf(stream));

        m.summary(); // 消费旧世代 10 条
        assertEquals(10L, ((Number) m.summary().get("injectionsTotal")).longValue());

        // 新一代场景产生同样 10 条（size == 旧 cursor）：只看 size < cursor 的旧逻辑会一条都不计
        epoch.set(2);
        stream.clear();
        for (int i = 0; i < 10; i++) {
            stream.add(injected());
        }
        m.summary();

        assertEquals(20L, ((Number) m.summary().get("injectionsTotal")).longValue(),
                "new epoch's first events must be counted from index 0");
        assertEquals(20L, ((Number) m.summary().get("eventsTotal")).longValue(),
                "per-type totals must include all 10 events of the new epoch");
    }

    @Test
    void sameEpochCursorStillAvoidsDoubleCounting() {
        AtomicLong epoch = new AtomicLong(7);
        List<Event> stream = new ArrayList<>(List.of(injected(), injected()));
        MetricsCollector m = new MetricsCollector(epoch::get, () -> List.copyOf(stream));

        m.summary();
        m.summary();
        assertEquals(2L, ((Number) m.summary().get("injectionsTotal")).longValue(),
                "same stream scraped repeatedly must not double count");

        stream.add(injected()); // 同世代尾部追加：只计新增的 1 条
        m.summary();
        assertEquals(3L, ((Number) m.summary().get("injectionsTotal")).longValue());
    }
}
