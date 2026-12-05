import type { Layer, Profile } from './types.js';

const PRECEDENCE =
  "More specific layers win on conflicts, except safety rules, which always win. When you apply a rule that overrides another, record it in the checklist item's `overrides`.";

const NUMBER: Record<Layer, number> = {
  safety: 1, universal: 2, personal: 3, program: 4, org: 5, project: 6, task: 7,
};

export interface RulesInput {
  safety: string;
  universal: string;
  personal: string;
  profiles: Profile[];
  project?: string;
  task?: string;
}

interface Section { layer: Layer; name: string; text: string | undefined }

export function buildRules(input: RulesInput): string {
  const byName = (a: Profile, b: Profile) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
  const profileSections = (layer: 'program' | 'org'): Section[] =>
    input.profiles.filter((p) => p.layer === layer).sort(byName)
      .map((p) => ({ layer, name: p.name, text: p.rules }));

  const sections: Section[] = [
    { layer: 'safety', name: '_safety', text: input.safety },
    { layer: 'universal', name: 'review-playbook', text: input.universal },
    { layer: 'personal', name: '_personal', text: input.personal },
    ...profileSections('program'),
    ...profileSections('org'),
    { layer: 'project', name: 'project', text: input.project },
    { layer: 'task', name: 'task', text: input.task },
  ];

  const parts = sections.flatMap((s) => {
    const body = s.text?.trim();
    return body ? [`## Layer ${NUMBER[s.layer]}: ${s.layer} (${s.name})\n\n${body}`] : [];
  });
  return [PRECEDENCE, ...parts].join('\n\n');
}
