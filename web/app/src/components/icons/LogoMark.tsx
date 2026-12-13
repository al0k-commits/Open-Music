import markSvg from '@/assets/logo-mark.svg?raw';

const markup = markSvg.replace('<svg ', '<svg width="100%" height="100%" ');
const bareMarkup = markup
  .replace(/<rect width="108" height="108"[^>]*\/>/, '')
  .replace(/fill="url\(#om-wave\)"/, 'fill="currentColor"')
  .replace(/viewBox="[^"]*"/, 'viewBox="17 24 74 60"');

export function LogoMark({ size = 20, className, bare = false }: { size?: number; className?: string; bare?: boolean }) {
  return (
    <span
      aria-hidden="true"
      className={className}
      style={{ display: 'inline-flex', width: size, height: size }}
      dangerouslySetInnerHTML={{ __html: bare ? bareMarkup : markup }}
    />
  );
}
