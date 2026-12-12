/**
 * The four tracks the guide divides into, and the sections in each, in order.
 *
 * This table is the section ordering. It used to be emergent: sections were
 * sorted by whichever of their chapters happened to carry the lowest `order`,
 * which meant the number line had to stay globally consistent across every
 * section at once. It had already run out. Language Basics owned 10 through 40
 * and the Standard Library started at 15, so there was no integer left to open
 * a section between them, and the cookbook had reached `92.7` and `92.9`
 * finding room for two recipes. Naming the order here instead leaves `order` to
 * do one job: sort chapters inside their own section, where the numbers only
 * ever have to agree with eight or ten neighbours.
 *
 * A track is a display and ordering concept, never a URL segment. Chapters stay
 * at `/orm/repo/`, not `/projects/orm/repo/`, so introducing this moved no page
 * and broke no link. It also means tracks need no index page of their own, and
 * `readingOrder()` emits no stop for one: the linear walk through the guide is
 * exactly what it was, and the pager gate that checks it needed no change.
 *
 * Why tracks exist at all: with one project the flat section list was fine. With
 * several, a reader following "next" off the end of Graphics lands in chapter
 * one of an ORM, and every link on the way resolves, so nothing fails. The
 * grouping is what tells them a project is a different kind of thing from a
 * topic tour before they are ten chapters into one.
 */
export interface Track {
  title: string;
  /** One line under the heading on the home page. */
  blurb: string;
  /** Section directories, in the order a reader meets them. */
  sections: string[];
}

export const TRACKS: Track[] = [
  {
    title: "Foundations",
    blurb: "The language and its standard library. Start here.",
    // Concurrency last, and a section of its own rather than seven chapters
    // inside Standard Library. The pages had existed for months and nobody
    // could find them: Standard Library is thirty chapters, so a reader
    // searching for how Zig does concurrency was handed one page out of the
    // middle of a list rather than a section they could read end to end.
    //
    // Last in the track because it is the one part of std a reader does not
    // need on day one, and because everything after Foundations leans on it.
    // Networking already sat after this track for that reason.
    //
    // `standard-library/io-interface` deliberately did not move with it.
    // Sixteen chapters in that section take an `init.io`, and pulling the
    // explanation of what that parameter is into a later section would leave
    // the filesystem, JSON and readers/writers chapters using something
    // nothing had introduced. This section links back to it instead.
    //
    // Comptime (`metaprogramming/`, because `/learn/comptime/` is the legacy
    // redirect to the Language Basics chapter) follows Language Basics, whose one comptime page is the
    // introduction this section starts from. It comes before Standard
    // Library because its programs use only the language and a writer.
    //
    // Working with Files follows Standard Library because it uses the Io,
    // Reader and Writer pages from it on every page. Its snippets run in the
    // browser: both runners preopen an empty directory as the current one.
    sections: [
      "getting-started",
      "language-basics",
      "metaprogramming",
      "standard-library",
      "files",
      "data-structures",
      "concurrency",
    ],
  },
  {
    title: "Groundwork",
    blurb: "What the machine does, from zero. The track assumes no C and no earlier systems work.",
    // After Foundations rather than before it, which is a claim about the
    // common reader rather than about difficulty. Most people arriving here can
    // already program and want Zig; sending them through nine chapters on what
    // a byte is before they have compiled anything is the wrong first
    // impression, and they can reach this track the moment they want it.
    //
    // Separate from Foundations because it answers a different question.
    // Foundations teaches the language: what `*T` means and what the compiler
    // will not let you do with it. This teaches the machine the language is
    // describing: that an address is a number, that a type is an agreement
    // about how to read bytes, that a size is a choice with a cost.
    //
    // The reader who needs it first is served by `/paths/`, whose "New to
    // systems programming" route puts these chapters ahead of Getting Started.
    // A reading path is a curated route and is allowed to disagree with the
    // sidebar; that is the whole reason it exists.
    sections: ["systems-from-scratch"],
  },
  {
    title: "Systems",
    blurb: "Zig and the world outside the process: networks, builds, C, wasm and pixels.",
    // The OS section first: a socket is a file descriptor, and Networking
    // opens by explaining what a handle is on its way to what an address is.
    // Networking next, and after Foundations rather than inside it: the
    // concurrency chapter needs `std.Io` and the protocol chapters lean on
    // the readers and writers taught in the Standard Library.
    sections: ["os", "networking", "build-system", "working-with-c", "webassembly", "graphics"],
  },
  {
    title: "Cookbook",
    blurb: "Recipes for tasks. Each recipe is a complete program that CI compiled and ran.",
    sections: ["how-to"],
  },
  {
    title: "From Scratch",
    blurb: "Rebuild the tools that you use every day, one program at a time, with only code that you wrote.",
    // A separate track rather than more Cookbook, because the pedagogy is
    // different. A recipe answers "how do I do X in Zig". These answer "what
    // is X, actually", and the answer is a complete program you could have
    // written yourself in 1975. The order is the one a from-scratch C course
    // takes, which is why `cat` comes before `wc` and `make` comes last: each
    // tool is allowed to assume the ones before it.
    // One section per phase of the sequence this follows. Phases land as they
    // are written rather than all at once, and a section listed here with no
    // chapters yet simply does not appear.
    sections: ["terminal", "unix-tools", "memory-allocators", "tiny-lang", "c-compiler", "web-server", "storage", "file-system", "raft", "dns", "tcp-ip", "browser"],
  },
  {
    title: "Projects",
    blurb: "One library at a time, designed in public, with one decision in each chapter.",
    // The game last, and it is the odd one out: the only project here with a
    // frame budget, and the only one whose output you judge by playing rather
    // than by reading. It earns its place because the discipline it needs is
    // the same one the other two teach, applied where it is least expected.
    sections: ["orm", "url-shortener", "lane-dodger", "paint", "chat-server"],
  },
  {
    title: "Practice",
    blurb: "The algorithms that a contest problem expects you to know. Each program prints the steps that it took.",
    // Last, because it is the one track that is not building towards
    // anything. A reader arrives with a problem and leaves with an
    // algorithm, and the chapters can be read in any order.
    sections: ["competitive-programming"],
  },
];

/**
 * Sections that are a different kind of thing from a set of chapters, and the
 * word for what they are.
 *
 * A track already says roughly this, but a track heading sits above a run of
 * sections and is easy to read past. A reader scanning the sidebar for "how do
 * I do X in Zig" should be able to tell at a glance that one of these is a
 * playable game rather than another topic tour, and decide accordingly.
 *
 * Deliberately sparse. A tag on every section is a tag on nothing: the whole
 * value is that the few that carry one stand out from the rest.
 */
export const SECTION_TAGS: Record<string, string> = {
  "lane-dodger": "raylib game",
};

/** Section directory to track title, for the lookup `navTracks` does. */
export const TRACK_OF = new Map(
  TRACKS.flatMap((track) => track.sections.map((slug) => [slug, track.title] as const)),
);

/**
 * The colour a section wears in the Arcade palette: its place in the table
 * above, cycled over the eight hues `global.css` defines. Derived rather than
 * assigned, so a new section gets a colour the moment it gets a row, and
 * neighbours in the sidebar never share one.
 *
 * The attribute this feeds is written on every palette and read by Arcade
 * only. Undefined for a slug that is not a section, which Astro renders as
 * no attribute at all.
 */
export const ARCADE_HUES = 8;
const SECTION_ORDER = TRACKS.flatMap((track) => track.sections);
export function sectionHue(slug: string): number | undefined {
  const at = SECTION_ORDER.indexOf(slug);
  return at < 0 ? undefined : at % ARCADE_HUES;
}
