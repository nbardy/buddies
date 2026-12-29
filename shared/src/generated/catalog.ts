// DO NOT EDIT - generated from catalog.jsonc
// Source: vendor/agent-cli-tool/catalog.jsonc (revision 2026-12-29.cursor-helium)
// Generator: shared/scripts/gen-catalog.ts
// Run: pnpm --filter @unleashd/shared gen:catalog

import type { CatalogProvider } from '../provider-catalog.js';

export const PROVIDER_MODEL_CATALOG: readonly CatalogProvider[] = [
  {
    "id": "pi",
    "displayName": "SoL-Pi",
    "shortName": "Pi",
    "models": [
      {
        "id": "anthropic/claude-opus-5-5",
        "displayName": "Opus 5.5",
        "reasoning": {
          "levels": [
            "off",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "openai-codex/gpt-6.1-sol",
        "displayName": "GPT-6.1 Sol",
        "reasoning": {
          "levels": [
            "off",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "meta/muse-wonder-1.0",
        "displayName": "Muse Wonder 1.0",
        "reasoning": {
          "levels": [
            "off",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      }
    ],
    "defaultModelId": "openai-codex/gpt-6.1-sol",
    "supportsDynamicModels": true,
    "aliases": {}
  },
  {
    "id": "claude",
    "displayName": "Claude",
    "shortName": "C",
    "models": [
      {
        "id": "claude-fable-5-2",
        "displayName": "Fable 5.2",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "claude-fable-5-1",
        "displayName": "Fable 5.1",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "claude-opus-5-5",
        "displayName": "Opus 5.5",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "claude-sonnet-5-5",
        "displayName": "Sonnet 5.5",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "claude-haiku-5-5",
        "displayName": "Haiku 5.5",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      }
    ],
    "defaultModelId": "claude-opus-5-5",
    "supportsDynamicModels": false,
    "aliases": {
      "sonnet": "claude-sonnet-5-5",
      "fable": "claude-fable-5-2"
    }
  },
  {
    "id": "codex",
    "displayName": "Codex",
    "shortName": "X",
    "models": [
      {
        "id": "gpt-6.3-astra",
        "displayName": "GPT-6.3 Astra",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra",
            "persistent"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-6.2-astra",
        "displayName": "GPT-6.2 Astra",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-6.2-sol",
        "displayName": "GPT-6.2 Sol",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-5.6-sol",
        "displayName": "GPT-5.6 Sol",
        "reasoning": {
          "levels": [
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-5.6-terra",
        "displayName": "GPT-5.6 Terra",
        "reasoning": {
          "levels": [
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-5.6-luna",
        "displayName": "GPT-5.6 Luna",
        "reasoning": {
          "levels": [
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-5.5",
        "displayName": "GPT-5.5",
        "reasoning": {
          "levels": [
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-5.4",
        "displayName": "GPT-5.4",
        "reasoning": {
          "levels": [
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-5.4-mini",
        "displayName": "GPT-5.4 Mini",
        "reasoning": {
          "levels": [
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-6-astra",
        "displayName": "GPT-6 Astra",
        "reasoning": {
          "levels": [
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-6.1-sol",
        "displayName": "GPT-6.1 Sol",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-6-sol",
        "displayName": "GPT-6 Sol",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-6-luna",
        "displayName": "GPT-6 Luna",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh",
            "max"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gpt-5.3-codex-spark",
        "displayName": "Codex Spark",
        "reasoning": {
          "levels": [
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "max",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      }
    ],
    "defaultModelId": "gpt-6.3-astra",
    "supportsDynamicModels": false,
    "aliases": {}
  },
  {
    "id": "opencode",
    "displayName": "OpenCode",
    "shortName": "O",
    "models": [
      {
        "id": "opencode/big-pickle",
        "displayName": "OpenCode Big Pickle (Free)"
      },
      {
        "id": "opencode/gpt-5-nano",
        "displayName": "OpenCode GPT-5 Nano (Free)"
      },
      {
        "id": "opencode/kimi-k2.5-free",
        "displayName": "OpenCode Kimi K2.5 Free"
      },
      {
        "id": "opencode/minimax-m2.5-free",
        "displayName": "OpenCode MiniMax M2.5 Free"
      },
      {
        "id": "meta/muse-spark-1.1",
        "displayName": "Muse Spark 1.1 (Meta)"
      },
      {
        "id": "meta/muse-spark-1.2-contributor",
        "displayName": "Muse Spark 1.2 Contributor (Meta)"
      },
      {
        "id": "meta/muse-spark-1.3",
        "displayName": "Muse Spark 1.3 (Meta)"
      },
      {
        "id": "meta/muse-spark-1.3-contributor",
        "displayName": "Muse Spark 1.3 Contributor (Meta)"
      }
    ],
    "defaultModelId": "opencode/big-pickle",
    "supportsDynamicModels": true,
    "aliases": {}
  },
  {
    "id": "gemini",
    "displayName": "Antigravity",
    "shortName": "G",
    "models": [
      {
        "id": "gemini-4-neon",
        "displayName": "Gemini 4 Neon",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gemini-4-carbon",
        "displayName": "Gemini 4 Carbon",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gemini-helium",
        "displayName": "Gemini Helium",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "gemini-4-hydrogen",
        "displayName": "Gemini 4 Hydrogen",
        "reasoning": {
          "levels": [
            "low",
            "medium",
            "high",
            "xhigh"
          ],
          "defaultEffort": "medium"
        }
      }
    ],
    "defaultModelId": "gemini-4-neon",
    "supportsDynamicModels": false,
    "aliases": {
      "gemini-3.1-pro-preview": "gemini-4-neon",
      "gemini-2.5-pro": "gemini-4-neon",
      "gemini-2.5-flash": "gemini-4-hydrogen",
      "gemini-2.0-flash": "gemini-4-hydrogen",
      "gemini-3.8-flash": "gemini-4-hydrogen"
    }
  },
  {
    "id": "cursor",
    "displayName": "Cursor",
    "shortName": "Cu",
    "models": [
      {
        "id": "composer-2.5",
        "displayName": "Composer 2.5"
      },
      {
        "id": "gemini-4-neon",
        "displayName": "Gemini 4 Neon"
      },
      {
        "id": "grok-4.7-xhigh",
        "displayName": "Grok 4.7 Extra High"
      },
      {
        "id": "grok-4.7-high",
        "displayName": "Grok 4.7 High"
      },
      {
        "id": "grok-4.7-medium",
        "displayName": "Grok 4.7 Medium"
      },
      {
        "id": "grok-4.7-low",
        "displayName": "Grok 4.7 Low"
      },
      {
        "id": "grok-4.7-xhigh-fast",
        "displayName": "Grok 4.7 Extra High Fast"
      },
      {
        "id": "grok-4.7-high-fast",
        "displayName": "Grok 4.7 High Fast"
      },
      {
        "id": "grok-4.7-medium-fast",
        "displayName": "Grok 4.7 Medium Fast"
      },
      {
        "id": "grok-4.7-low-fast",
        "displayName": "Grok 4.7 Low Fast"
      },
      {
        "id": "claude-sonnet-5-6-max",
        "displayName": "Sonnet 5.6 Max"
      },
      {
        "id": "claude-sonnet-5-6-xhigh",
        "displayName": "Sonnet 5.6 Extra High"
      },
      {
        "id": "claude-sonnet-5-6-high",
        "displayName": "Sonnet 5.6 High"
      },
      {
        "id": "claude-sonnet-5-6-medium",
        "displayName": "Sonnet 5.6 Medium"
      },
      {
        "id": "claude-sonnet-5-6-low",
        "displayName": "Sonnet 5.6 Low"
      },
      {
        "id": "claude-opus-5-6-max",
        "displayName": "Opus 5.6 Max"
      },
      {
        "id": "claude-opus-5-6-xhigh",
        "displayName": "Opus 5.6 Extra High"
      },
      {
        "id": "claude-opus-5-6-high",
        "displayName": "Opus 5.6 High"
      },
      {
        "id": "claude-opus-5-6-medium",
        "displayName": "Opus 5.6 Medium"
      },
      {
        "id": "claude-opus-5-6-low",
        "displayName": "Opus 5.6 Low"
      },
      {
        "id": "cursor-grok-4.5-high",
        "displayName": "Grok 4.5 High"
      },
      {
        "id": "cursor-grok-4.5-medium",
        "displayName": "Grok 4.5 Medium"
      },
      {
        "id": "cursor-grok-4.5-low",
        "displayName": "Grok 4.5 Low"
      }
    ],
    "defaultModelId": "composer-2.5",
    "supportsDynamicModels": false,
    "aliases": {
      "composer-2": "composer-2.5",
      "composer2": "composer-2.5",
      "composer-2-fast": "composer-2.5",
      "composer-2.5-fast": "composer-2.5",
      "grok-4.5": "cursor-grok-4.5-high",
      "grok-4.7": "grok-4.7-high",
      "claude-sonnet-5-6": "claude-sonnet-5-6-high",
      "claude-opus-5-6": "claude-opus-5-6-high"
    }
  },
  {
    "id": "muse",
    "displayName": "Muse",
    "shortName": "M",
    "models": [
      {
        "id": "muse-spark-1.1",
        "displayName": "Muse Spark 1.1",
        "reasoning": {
          "levels": [
            "none",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "muse-spark-1.2-contributor",
        "displayName": "Muse Spark 1.2 Contributor",
        "reasoning": {
          "levels": [
            "none",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "muse-spark-1.3",
        "displayName": "Muse Spark 1.3",
        "reasoning": {
          "levels": [
            "none",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "muse-spark-1.3-contributor",
        "displayName": "Muse Spark 1.3 Contributor",
        "reasoning": {
          "levels": [
            "none",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "muse-wonder-1.0",
        "displayName": "Muse Wonder 1.0",
        "reasoning": {
          "levels": [
            "none",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      },
      {
        "id": "muse-wonder-full-1.0",
        "displayName": "Muse Wonder Full 1.0",
        "reasoning": {
          "levels": [
            "none",
            "minimal",
            "low",
            "medium",
            "high",
            "xhigh",
            "ultra"
          ],
          "defaultEffort": "medium"
        }
      }
    ],
    "defaultModelId": "muse-spark-1.3-contributor",
    "supportsDynamicModels": false,
    "aliases": {}
  }
];
