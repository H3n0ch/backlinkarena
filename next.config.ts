import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  /* config options here */
  experimental: {
    agentFeedback: true,
    // Admin logo uploads (max 2 MB) go through a server action.
    serverActions: { bodySizeLimit: "3mb" },
  },
  cacheComponents: true,
  // Entering is paid now (0021): the old "free backlinks" landing page goes to pricing.
  async redirects() {
    return [{ source: "/free-backlinks", destination: "/#pricing", permanent: true }];
  },
  partialPrefetching: true,
  turbopack: {
    rules: {
      "*.css": {
        loaders: ["@tailwindcss/turbopack"],
        as: "*.css",
      },
    },
  },
};

export default nextConfig;
