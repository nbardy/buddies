/** Three pulsing dots: "is replying" / "is checking" / "thinking". Respects reduced motion. */
export function TypingDots({
  size = 'sm',
  className,
}: {
  size?: 'sm' | 'md' | 'lg';
  className?: string;
}) {
  const variant = size === 'sm' ? '' : ` ui-typing-dots--${size}`;
  return (
    <span
      className={`ui-typing-dots${variant}${className ? ` ${className}` : ''}`}
      aria-hidden="true"
    >
      <span />
      <span />
      <span />
    </span>
  );
}
