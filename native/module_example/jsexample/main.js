const categories = [
  { id: "romance", name: "言情" },
  { id: "suspense", name: "悬疑" },
];
const dramasPerPage = 12;
const pages = 3;
const episodes = 8;

function validCategory(category) {
  return category === "" || categories.some((entry) => entry.id === category);
}

function drama(sourceId) {
  const title = "JS 示例短剧 " + sourceId;
  return {
    id: host.dramaId(sourceId),
    source: host.source,
    sourceId,
    title,
    name: title,
    desc: "JS 示例模块生成的假数据。",
    intro: "JS 示例模块生成的假数据。",
    totalEpisode: episodes,
  };
}

function dramaPage(page, sourceId) {
  if (page < 1 || page > pages) {
    return { items: [], hasMore: false };
  }
  const items = [];
  for (let offset = 1; offset <= dramasPerPage; offset++) {
    items.push(drama(sourceId((page - 1) * dramasPerPage + offset)));
  }
  return { items, hasMore: page < pages };
}

module.exports = {
  validCategory,

  categories() {
    return categories;
  },

  catalogPage(page, category) {
    if (!validCategory(category)) {
      throw new Error("JS 示例模块没有分类 " + category);
    }
    const prefix = category || categories[0].id;
    return dramaPage(page, (index) => prefix + "-" + index);
  },

  search(page, query) {
    if (query.trim() === "") {
      return { items: [], hasMore: false };
    }
    return dramaPage(page, (index) => "search-" + index);
  },

  detail(sourceId) {
    if (sourceId.trim() === "") {
      throw new Error("JS 示例模块剧集 ID 为空");
    }
    const chapters = [];
    for (let episode = 1; episode <= episodes; episode++) {
      chapters.push({
        id: host.chapterId(sourceId, String(episode)),
        source: host.source,
        title: "第 " + episode + " 集",
        currentEpisode: episode,
      });
    }
    return { drama: drama(sourceId), chapters };
  },

  // 演员能力示范：解析详情页主演阵容。真实模块应解析详情 HTML。
  actresses(sourceId) {
    if (sourceId.trim() === "") {
      return { items: [] };
    }
    return {
      items: [
        {
          id: "star-1",
          sourceId: host.source,
          name: "瀬戸環奈（示例）",
          aliases: ["瀬戸环奈", "Seto Kanna"],
          avatarUrl: "",
          worksCount: 24,
        },
        {
          id: "star-2",
          sourceId: host.source,
          name: "示例演员二",
          aliases: [],
          avatarUrl: "",
          worksCount: 8,
        },
      ],
    };
  },

  // 演员作品示范：真实模块应请求演员主页或按演员名搜索。
  actressWorks(actress, page, filter) {
    if (!actress || !actress.id) {
      return { items: [], hasMore: false };
    }
    const limit = 8;
    const total = actress.id === "star-1" ? 24 : 8;
    const start = (page - 1) * limit;
    const items = [];
    for (let index = start; index < Math.min(start + limit, total); index++) {
      items.push(
        drama((actress.id || "star") + "-" + filter + "-" + index),
      );
    }
    return { items, hasMore: start + limit < total, degraded: false };
  },

  resolveMedia() {
    throw new Error("JS 示例模块只有假数据，不能播放");
  },
};
