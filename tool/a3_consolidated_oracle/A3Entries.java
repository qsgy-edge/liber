package io.liber.oracle.nested;

import io.liber.oracle.fields.FieldOracle;

/** The manifest exposes only these fixed-corpus constructors. */
public final class A3Entries {
    private A3Entries() {}

    public static final class BookUrlMarkers extends FieldOracle {
        public BookUrlMarkers() { super(new A3Run(A3Corpora.BOOK_URL_MARKERS)); }
    }
    public static final class ChapterIdentity extends FieldOracle {
        public ChapterIdentity() { super(new A3Run(A3Corpora.CHAPTER_IDENTITY)); }
    }
    public static final class ChapterLifecycle extends FieldOracle {
        public ChapterLifecycle() { super(new A3Run(A3Corpora.CHAPTER_LIFECYCLE)); }
    }
    public static final class ChapterRelative extends FieldOracle {
        public ChapterRelative() { super(new A3Run(A3Corpora.CHAPTER_RELATIVE)); }
    }
    public static final class ReaderFollowthrough extends FieldOracle {
        public ReaderFollowthrough() { super(new A3Run(A3Corpora.READER_FOLLOWTHROUGH)); }
    }
    public static final class ReaderJsonReplace extends FieldOracle {
        public ReaderJsonReplace() { super(new A3Run(A3Corpora.READER_JSON_REPLACE)); }
    }
    public static final class ReaderTitleLifecycle extends FieldOracle {
        public ReaderTitleLifecycle() { super(new A3Run(A3Corpora.READER_TITLE_LIFECYCLE)); }
    }
    public static final class HtmlScalar extends SelectedHtmlOracle {
        public HtmlScalar() { super(new A3Run(A3Corpora.HTML_SCALAR)); }
    }
    public static final class HtmlList extends SelectedHtmlOracle {
        public HtmlList() { super(new A3Run(A3Corpora.HTML_LIST)); }
    }
    public static final class ReaderReplace extends SelectedReaderOracle {
        public ReaderReplace() { super(new A3Run(A3Corpora.READER_REPLACE)); }
    }
}
