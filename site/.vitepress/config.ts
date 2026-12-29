import { defineConfig } from 'vitepress'

const repo = 'https://github.com/cmpadden/yam'

export default defineConfig({
  title: 'yam',
  appearance: 'force-auto',
  description: 'A terminal multiplexer with persistent sessions, powered by libghostty.',
  transformPageData({ frontmatter }, { siteConfig }) {
    frontmatter.head ??= []
    frontmatter.head.push(['link', {
      rel: 'icon',
      type: 'image/png',
      href: `${siteConfig.site.base}yam-logo.png`,
    }])
  },
  markdown: {
    config(md) {
      const renderLink = md.renderer.rules.link_open!
      md.renderer.rules.link_open = (tokens, index, options, env, renderer) => {
        const token = tokens[index]
        const href = token.attrGet('href')
        // The included guide also lives on GitHub, where these relative links resolve.
        if (env.relativePath === 'docs/index.md' && href?.startsWith('../')) {
          token.attrSet('href', new URL(href, `${repo}/blob/main/docs/`).href)
        }
        return renderLink(tokens, index, options, env, renderer)
      }
    },
  },
  themeConfig: {
    logo: '/yam-logo.png',
    nav: [{ text: 'Docs', link: '/docs/' }],
    sidebar: {
      '/docs/': [{ text: 'User guide', link: '/docs/' }],
    },
    socialLinks: [{ icon: 'github', link: repo }],
    search: { provider: 'local' },
  },
})
