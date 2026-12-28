<script setup>
import { computed } from 'vue'

const props = defineProps({ finished: Number, total: Number })
const percent = computed(() => Math.floor((props.finished / props.total) * 100))
</script>

<template>
  <section class="crossing" aria-labelledby="crossing-title">
    <h2 id="crossing-title">
      <strong>{{ finished.toLocaleString() }}</strong> of {{ total.toLocaleString() }} Macs have finished
    </h2>
    <div
      class="route"
      role="meter"
      aria-label="Macs finished"
      aria-valuemin="0"
      :aria-valuemax="total"
      :aria-valuenow="finished"
      :style="{ '--progress': finished / total }"
    >
      <div class="ferry">
        <span class="percent">{{ percent }}%</span>
        <svg viewBox="0 0 72 36" width="108" height="54" aria-hidden="true">
          <path class="cabin" d="M20 20V10h30l6 10zM28 10V3h7v7z" />
          <path class="windows" d="M25 13h5v4h-5zM33 13h5v4h-5zM41 13h5v4h-5z" />
          <path class="hull" d="M3 20h66l-8 13H12z" />
        </svg>
      </div>
      <div class="water"><div class="travelled" /></div>
    </div>
    <div class="shores"><span>Old MDM</span><span>New MDM</span></div>
  </section>
</template>
