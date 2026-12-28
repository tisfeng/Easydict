import { getCollection } from 'astro:content';
import documents from '../docs-map.json';
import type { Locale } from './content';

export async function documentPages(locale: Locale) {
  const entries = await getCollection('docs');
  const navigation = documents.map(({ slug, group }) => {
    const entry = entries.find(item => item.id === `${locale}/${slug || 'index'}`);
    if (!entry) throw new Error(`Missing document: ${locale}/${slug || 'index'}`);
    return { slug, group, entry };
  });
  return navigation.map(document => ({
    params: { slug: document.slug || undefined },
    props: { locale, document, navigation },
  }));
}

export type DocumentProps = Awaited<ReturnType<typeof documentPages>>[number]['props'];
