// Explicit account rates only. Never assume an official provider's prices apply
// to a relay. Input is the uncached bucket; reasoning is included in output.
const isCount = (value) => Number.isSafeInteger(value) && value >= 0;

export function observedPromptTokens(usage) {
  if (!usage || !isCount(usage.inputTokens)) return null;
  const buckets = [usage.cacheReadTokens, usage.cacheWriteTokens];
  if (buckets.some((value) => value != null && !isCount(value))) return null;
  const known = usage.inputTokens + buckets.reduce((sum, value) => sum + (value ?? 0), 0);
  if (!isCount(known)) return null;
  const complete = buckets.every(isCount);
  if (usage.totalTokens == null) return complete ? known : null;
  if (!isCount(usage.totalTokens) || !isCount(usage.outputTokens)) return null;
  const prompt = usage.totalTokens - usage.outputTokens;
  return prompt >= known && (!complete || prompt === known) ? prompt : null;
}

export function estimateRequestCost(rates, { provider, model }, usage, route) {
  if (!Array.isArray(rates) || !usage || !route?.digest) return null;
  const matches = rates.filter((rate) => rate?.provider === provider && rate.model === model && rate.routeDigest === route.digest);
  if (matches.length !== 1) return null;
  const { currency, tiers } = matches[0];
  if (typeof currency !== 'string' || !/^[A-Z]{3}$/.test(currency) || !Array.isArray(tiers) || !tiers.length) return null;
  const fields = ['inputTokens', 'cacheReadTokens', 'cacheWriteTokens', 'outputTokens'];
  const counts = fields.map((field) => usage[field]);
  if (counts.some((count) => !Number.isSafeInteger(count) || count < 0)) return null;
  const [input, read, write, output] = counts;
  const prompt = input + read + write;
  if (!Number.isSafeInteger(prompt + output) || (usage.totalTokens != null && usage.totalTokens !== prompt + output)) return null;
  let last = -1;
  let selected;
  for (const tier of tiers) {
    if (!tier || !Number.isSafeInteger(tier.minPromptTokens) || tier.minPromptTokens <= last) return null;
    last = tier.minPromptTokens;
    if (last <= prompt) selected = tier;
  }
  if (!selected) return null;
  const prices = ['input', 'cacheRead', 'cacheWrite', 'output'].map((field) => selected[field]);
  if (prices.some((value) => typeof value !== 'number' || !Number.isFinite(value) || value < 0)) return null;
  const amount = counts.reduce((sum, count, i) => sum + (count / 1_000_000) * prices[i], 0);
  return Number.isFinite(amount) ? { currency, amount } : null;
}
