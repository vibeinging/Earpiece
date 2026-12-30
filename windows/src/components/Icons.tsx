const paths = {
  doc: "M5 3h10l4 4v14H5z M14 3v6h5M9 13h6m-6 4h5",
  todo: "M21 11v7a3 3 0 0 1-3 3H6a3 3 0 0 1-3-3V6a3 3 0 0 1 3-3h10M8 11l4 4 9-11",
  search: "M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0M15 15l6 6",
  settings:
    "M3 7h5m5 0h8M3 17h10m5 0h3M13 7a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0M18 17a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0",
  wave: "M3 10v4m4-9v14m5-17v20m5-15v10m4-7v4",
  spark: "M10 4q0 8 8 9-8 1-8 9-1-8-8-9 7-1 8-9ZM19 2v6m-3-3h6",
  copy: "M9 8h12v13H9zM5 16H3V3h12v2",
  close: "M6 6l12 12M6 18L18 6",
  minus: "M5 12h14",
  captions: "M3 4h18v13h-9l-5 4v-4H3zM7 9h4m2 0h4m-10 4h10",
  expand: "M4 10V4h6M4 4l6 6m10 4v6h-6m6 0-6-6",
  contract: "M10 4v6H4m6 0L4 4m10 16v-6h6m-6 0 6 6",
  send: "M12 20V4m-7 7 7-7 7 7",
  next: "M9 5l7 7-7 7",
  note: "M20 13v7H4V4h8m-3 11 1-4 9-9 3 3-9 9z",
  shield: "M12 2L3 6q0 12 9 16 9-4 9-16zM8 12l3 3 5-6",
  warning: "M12 3 2 21h20zM12 10v4m0 3v.3",
  clock: "M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 7v5l4 2",
  code: "M7 7l-5 5 5 5m10-10 5 5-5 5M14 4l-4 16",
  trash: "M3 6h18M9 6V3h6v3M6 6l1 15h10l1-15M10 10v7m4-7v7",
  play: "M6 4v16l14-8z",
  pause: "M8 4v16m8-16v16",
  plus: "M12 4v16M4 12h16",
};
export type IconName = keyof typeof paths;
export function Icon({ name }: { name: IconName }) {
  return (
    <svg
      aria-hidden="true"
      width="18"
      height="18"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.65"
      strokeLinecap="round"
      strokeLinejoin="round"
    >
      <path d={paths[name]} />
    </svg>
  );
}
export function Tool({
  name,
  title,
  onClick,
}: {
  name: IconName;
  title: string;
  onClick: () => void;
}) {
  return (
    <button type="button" aria-label={title} title={title} onClick={onClick}>
      <Icon name={name} />
    </button>
  );
}
