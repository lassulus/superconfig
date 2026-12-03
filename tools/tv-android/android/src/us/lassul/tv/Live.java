package us.lassul.tv;

import java.util.ArrayList;
import java.util.List;

/**
 * Tells the TV screens and TvService that the TV changed, so they redraw. Main thread only; the
 * app's screens and services share the process.
 */
final class Live {
    private static final List<Runnable> watchers = new ArrayList<>();

    private Live() {}

    static void watch(Runnable watcher) {
        watchers.add(watcher);
    }

    static void unwatch(Runnable watcher) {
        watchers.remove(watcher);
    }

    static void changed() {
        for (Runnable watcher : new ArrayList<>(watchers)) {
            watcher.run();
        }
    }
}
