//! Flat records out of a small XML reply (an S3 listing page).
//!
//! `roxmltree` resolves entities and CDATA and refuses a DTD, so no external
//! or expanding entity is ever read. Names match whatever their namespace:
//! AWS sets a default one, S3-compatible stores may not.

use roxmltree::{Document, Node};

/// `head` (the text of each named child of `root`) and, per tag, the text of
/// each of `fields` in every child of `root` with that tag, in document order.
#[derive(Debug, PartialEq)]
pub struct Records<'d> {
    pub head: Vec<&'d str>,
    pub rows: Vec<Vec<Vec<&'d str>>>,
}

/// The records under the first `root` element, `None` when there is none. A
/// missing or empty element reads as `""`.
pub fn records<'d>(
    doc: &'d Document<'_>,
    root: &str,
    head: &[&str],
    tags: &[&str],
    fields: &[&str],
) -> Option<Records<'d>> {
    let root = doc.descendants().find(|n| n.has_tag_name(root))?;
    Some(Records {
        head: texts(root, head),
        rows: tags
            .iter()
            .map(|tag| {
                root.children()
                    .filter(|n| n.has_tag_name(*tag))
                    .map(|n| texts(n, fields))
                    .collect()
            })
            .collect(),
    })
}

fn texts<'d>(node: Node<'d, '_>, names: &[&str]) -> Vec<&'d str> {
    names
        .iter()
        .map(|name| {
            node.children()
                .find(|n| n.has_tag_name(*name))
                .and_then(|n| n.text())
                .unwrap_or("")
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    type Row = Vec<String>;

    fn read(xml: &str) -> Option<(Row, Vec<Vec<Row>>)> {
        let doc = Document::parse(xml).ok()?;
        let r = records(&doc, "R", &["More"], &["A", "B"], &["K", "V"])?;
        let own = |v: Vec<&str>| v.into_iter().map(String::from).collect::<Vec<_>>();
        let rows = r.rows.into_iter();
        Some((
            own(r.head),
            rows.map(|t| t.into_iter().map(own).collect()).collect(),
        ))
    }

    #[test]
    fn groups_by_tag_and_reads_missing_as_empty() {
        let xml = r#"<?xml version="1.0"?>
          <R xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><More>true</More>
            <B><K>b1</K><V/></B><A><V>2</V><K>a1</K></A><B><K>b2</K></B></R>"#;
        let (head, rows) = read(xml).unwrap();
        assert_eq!(head, ["true"]);
        assert_eq!(
            rows,
            [vec![vec!["a1", "2"]], vec![vec!["b1", ""], vec!["b2", ""]]]
        );
    }

    #[test]
    fn resolves_entities_and_cdata_in_one_text() {
        let xml = "<R><A><K>&quot;x&#x41;&amp;<![CDATA[<y>]]>z&quot;</K></A></R>";
        assert_eq!(read(xml).unwrap().1[0], [["\"xA&<y>z\"", ""]]);
    }

    #[test]
    fn refuses_a_dtd_bad_xml_and_a_missing_root() {
        assert_eq!(
            read("<!DOCTYPE R [<!ENTITY e 'x'>]><R><A><K>&e;</K></A></R>"),
            None
        );
        assert_eq!(read("<R><A></R>"), None);
        assert_eq!(read("<Other/>"), None);
    }
}
