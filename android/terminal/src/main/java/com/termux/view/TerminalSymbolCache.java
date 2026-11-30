package com.termux.view;

import java.util.Arrays;

/** Fixed metadata budget, including negative coverage answers; no boxing on a hit. */
final class TerminalSymbolCache<V> {
    private final int[] keys = new int[TerminalSymbolFallback.SYMBOL_CACHE_CAPACITY * 2];
    private final Object[] values = new Object[keys.length];
    private int size;

    int size() { return size; }

    private int slot(int key) {
        int slot = (key * 0x9e3779b9) & (keys.length - 1);
        while (values[slot] != null && keys[slot] != key) slot = (slot + 1) & (keys.length - 1);
        return slot;
    }

    @SuppressWarnings("unchecked")
    V get(int key) { return (V) values[slot(key)]; }

    void put(int key, V value) {
        int slot = slot(key);
        if (values[slot] == null && size == TerminalSymbolFallback.SYMBOL_CACHE_CAPACITY) {
            Arrays.fill(values, null);
            size = 0;
            slot = slot(key);
        }
        if (values[slot] == null) size++;
        keys[slot] = key;
        values[slot] = value;
    }
}
