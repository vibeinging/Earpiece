// Render meeting text as React nodes. Never enable HTML or external images in model output.
export default function MarkdownView({ text }: { text: string }) {
  return (
    <div className="markdown">
      {text
        .split(/(`[^`\n]+`|\*\*[^*\n]+\*\*)/g)
        .map((part, i) =>
          i % 2 ? (
            part.startsWith("`") ? (
              <code key={i}>{part.slice(1, -1)}</code>
            ) : (
              <strong key={i}>{part.slice(2, -2)}</strong>
            )
          ) : (
            part
          )
        )}
    </div>
  );
}
