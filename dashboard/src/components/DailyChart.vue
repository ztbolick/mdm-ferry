<script setup>
import { computed, ref } from 'vue'
import { dailyCounts, formatDay } from '../migration.js'

const props = defineProps({ devices: Array })

const bins = computed(() => dailyCounts(props.devices))
const weekly = computed(() => bins.value[0]?.weekly)
const peak = computed(() => Math.max(...bins.value.map((bin) => bin.count)))
const step = computed(() => {
  const rough = peak.value / 3
  const magnitude = 10 ** Math.floor(Math.log10(Math.max(rough, 1)))
  return [1, 2, 5, 10].map((n) => n * magnitude).find((n) => n >= rough)
})
const top = computed(() => Math.ceil(peak.value / step.value) * step.value)
const ticks = computed(() => Array.from({ length: top.value / step.value + 1 }, (_, i) => i * step.value))
const labelEvery = computed(() => Math.max(1, Math.ceil(bins.value.length / 6)))
const peakIndex = computed(() => bins.value.findIndex((bin) => bin.count === peak.value))

const active = ref(null)
const describe = (bin) => `${weekly.value ? 'Week of ' : ''}${formatDay(bin.date)}`
const macs = (count) => `${count.toLocaleString()} ${count === 1 ? 'Mac' : 'Macs'}`

function move(event, offset) {
  const bars = [...event.currentTarget.parentElement.children]
  bars[bars.indexOf(event.currentTarget) + offset]?.focus()
}
</script>

<template>
  <section v-if="bins.length" class="panel" aria-labelledby="daily-title">
    <h2 id="daily-title">Macs that left their old MDM each {{ weekly ? 'week' : 'day' }}</h2>
    <div class="chart">
      <div class="grid" aria-hidden="true">
        <span v-for="tick in ticks" :key="tick" :style="{ bottom: `${(tick / top) * 100}%` }">{{ tick }}</span>
      </div>
      <div class="bars" @pointerleave="active = null">
        <div
          v-for="(bin, index) in bins"
          :key="index"
          class="slot"
          role="img"
          :tabindex="index === (active ?? 0) ? 0 : -1"
          :aria-label="`${describe(bin)}: ${macs(bin.count)}`"
          @pointerenter="active = index"
          @focus="active = index"
          @blur="active = null"
          @keydown.right.prevent="move($event, 1)"
          @keydown.left.prevent="move($event, -1)"
        >
          <div v-if="bin.count" class="bar" :style="{ height: `${(bin.count / top) * 100}%` }">
            <span v-if="index === peakIndex && active === null" class="cap">{{ bin.count }}</span>
          </div>
          <span v-if="index % labelEvery === 0" class="tick">{{ formatDay(bin.date) }}</span>
          <div v-if="active === index" class="tooltip" :class="{ left: index > bins.length / 2 }">
            <strong>{{ macs(bin.count) }}</strong>
            <span>{{ describe(bin) }}</span>
          </div>
        </div>
      </div>
    </div>
  </section>
</template>
