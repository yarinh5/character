type CharacterProse = {
  full_description?: string | null;
  short_description?: string | null;
  personality?: string | null;
};

function comparablePhrase(text: string) {
  // Match whole words even when the legacy text is now part of a sentence.
  const words = text.replace(/[\s\p{P}]+/gu, " ").trim();
  return ` ${words || text} `;
}

export function characterBio(character: CharacterProse) {
  const description =
    character.full_description?.trim() || character.short_description?.trim() || "";
  const personality = character.personality?.trim();
  const extra =
    personality && !comparablePhrase(description).includes(comparablePhrase(personality))
      ? personality
      : "";
  return { description, extra, text: [description, extra].filter(Boolean).join("\n\n") };
}

const previewLimit = 160;

export function characterPreview(bio: string | null | undefined) {
  const text = bio?.trim().replace(/\s+/g, " ");
  if (!text) return null;
  const characters = Array.from(text);
  if (characters.length <= previewLimit) return text;
  return (
    characters
      .slice(0, previewLimit - 1)
      .join("")
      .trimEnd() + "…"
  );
}
