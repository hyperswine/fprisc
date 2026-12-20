// Optional, independently built Spot adapter. See tools/srs/README.md.
// One graph per process. Only dense integer IDs cross the boundary.
#include <spot/kripke/kripkegraph.hh>
#include <spot/tl/apcollect.hh>
#include <spot/tl/parse.hh>
#include <spot/twaalgos/emptiness.hh>
#include <spot/twaalgos/translate.hh>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
void require(bool ok) {
    if (!ok) throw std::runtime_error("invalid graph or formula");
}

int check() {
    std::string version;
    unsigned n, edges, count;
    require(bool(std::cin >> version >> n >> edges >> count));
    require(version == "srs-spot-v1" && n && n <= 1000000 &&
            edges <= 10000000 && count <= 4096);
    auto dict = spot::make_bdd_dict();
    auto graph = spot::make_kripke_graph(dict);
    std::vector<bdd> aps;
    for (unsigned i = 0; i < count; ++i)
        aps.push_back(bdd_ithvar(graph->register_ap("p" + std::to_string(i))));
    for (unsigned i = 0; i < n; ++i) {
        std::string bits;
        require(bool(std::cin >> bits));
        require(count ? bits.size() == count : bits == "-");
        bdd label = bddtrue;
        for (unsigned j = 0; j < count; ++j) {
            require(bits[j] == '0' || bits[j] == '1');
            label &= (bits[j] == '1' ? aps[j] : !aps[j]);
        }
        graph->new_state(label);
    }
    graph->set_init_state(0);
    std::vector<bool> terminal(n, true);
    for (unsigned i = 0; i < edges; ++i) {
        unsigned u, v;
        require(bool(std::cin >> u >> v) && u < n && v < n);
        graph->new_edge(u, v);
        terminal[u] = false;
    }
    for (unsigned i = 0; i < n; ++i)
        if (terminal[i]) graph->new_edge(i, i);

    std::string formula;
    require(bool(std::getline(std::cin >> std::ws, formula)));
    require(std::cin.peek() == std::char_traits<char>::eof());
    auto parsed = spot::parse_infix_psl(formula);
    require(parsed.errors.empty() && parsed.f && parsed.f.is_ltl_formula());
    spot::atomic_prop_set names;
    spot::atomic_prop_collect(parsed.f, &names);
    for (const auto& ap : names) {
        const auto& name = ap.ap_name();
        require(name.size() >= 2 && name.front() == 'p');
        auto index = std::stoul(name.substr(1));
        require(index < count && name == "p" + std::to_string(index));
    }

    auto negated = spot::translator(dict).run(spot::formula::Not(parsed.f));
    auto run = graph->intersecting_run(negated);
    if (!run) {
        std::cout << "verified\n";
        return 0;
    }
    require(!run->cycle.empty() && run->prefix.size() + run->cycle.size() <= 1000000);
    std::cout << "violated " << run->prefix.size() << ' ' << run->cycle.size();
    for (auto steps : {&run->prefix, &run->cycle})
        for (const auto& step : *steps)
            std::cout << ' ' << graph->state_number(step.s);
    std::cout << '\n';
    return 0;
}
} // namespace

int main() {
    try {
        return check();
    } catch (const std::exception& e) {
        std::cerr << "srs-spot: " << e.what() << '\n';
    } catch (...) {
        std::cerr << "srs-spot: unknown backend error\n";
    }
    return 2;
}
