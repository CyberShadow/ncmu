module ncmu.model.model;

import ncmu.model.palette : Color;

enum Role : ubyte { normal, remainder, outside, pruned }
enum Axis { type, units, processes, files }
enum Grouping { parentTree, program }
enum Accounting { fair, represented, exclusive, rss }

struct TreeId
{
    string perspective;
    Axis axis;
    Grouping grouping;
    Accounting accounting;
}

struct TypeInfo
{
    string name;
    Color color;
    bool hatched;
    string legend;
}

final class Node
{
    string name;
    string key;
    Role role;
    bool unresolved;
    uint prunedCount;
    long bytes;
    long rss = -1;
    long[] comp;
    Node parent;
    Node[] children;
    Node[] childrenByRss;
    size_t siblingIndex;
    size_t rssSiblingIndex;
}

final class Tree
{
    Node root;
    TypeInfo[] types;
    Node[string] byKey;
    bool hasRss;
}

final class Model
{
    string[] perspectives;
    Tree[TreeId] trees;
    string capturedAt;
    string[] provenance;
}
